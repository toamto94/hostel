# Routing

Which tenant data belongs to, where it goes, and when it is dropped.

## Where data goes

For metrics and logs separately:

1. If the namespace matches `tenantNamespaceSelector` (a prefix, a regex that must match the
   whole name, or a [label](#tenants-by-namespace-label)), it is a tenant namespace. Its data goes to the first entry in
   `tenantDestinations` that matches.
2. Tenant data is dropped and counted if no entry matches, or if the matching entry has no
   exporter for the signal. It never goes to the platform backends.
3. Everything else goes to `platformDestination`: data of the other namespaces, and data
   without a namespace, such as node metrics.

A **misspelled tenant name** does not match, so it counts as a platform namespace. hostel can
report such names, see [Report misspelled names](operations.md#report-misspelled-names).

## Tenants by namespace label

If names do not tell tenants apart, let labels of the namespace do it. `labels` maps each
variable to a label key:

```yaml
tenantNamespaceSelector:
  labels: {tenant: hostel.io/tenant, env: hostel.io/env}
```

A namespace with the label for `tenant` is a tenant namespace. The variables work as those of
a pattern do, in headers and in `match`. A changed label takes effect within seconds, without
a restart; data that was already sent stays where it is.

`labels` and `pattern` can be combined:

- The **name wins**, because it cannot be changed. A label only gives the values that the name
  does not give.
- With a pattern, `labels` may leave out `tenant`. Then only the name makes a tenant
  namespace, and a label adds, for example, the environment.
- If a label gives `tenant`, `labels` must cover all other variables of the pattern, too.

Data is dropped and counted, never sent to the platform, if

- a tenant namespace has no value for one of the variables in `labels`, or an empty one
  (`filter/tenant-incomplete-*`), or
- `labels` has `tenant`, and the collector does not know the namespace, so it cannot tell whose
  it is (`filter/tenant-unknown-*`). This affects the last logs of a deleted namespace.

A **forgotten label** makes a namespace a platform namespace. `nearMiss.pattern` can report
those with a suspicious name.

Whoever can change these labels chooses the tenant. So the chart installs an admission policy
that protects them, see [Tenant labels](permissions.md#tenant-labels).

## Whose data it is

| Data | Belongs to |
| --- | --- |
| Container logs | the namespace in the path of the log file, which the kubelet sets |
| Kubernetes events | the namespace of the object |
| Scraped metrics | the namespace of the scraped pod. Labels on its metrics page do not change that. |
| kube-state-metrics, kubelet and cAdvisor | the namespace that the series is about, from its `namespace` label |
| Pushed data (OTLP) | the namespace of the pod that opened the connection |

For your own jobs that report on other namespaces, see
[Own scrape jobs](metrics.md#own-scrape-jobs).

### Pushed data

- Pod and namespace attributes set by the sender are replaced, and a `namespace` label on
  pushed metrics does not select a tenant.
- A gateway that forwards data of other pods is seen as the sender of all of it.
- **Data without a known pod is dropped**, whatever namespace it claims, because it may
  belong to a tenant. This affects the first pushes of a new pod, and pushes from
  host-network pods or from outside the cluster. To accept the latter two, see
  [Trusted senders](#trusted-senders).
- The collector counts dropped data in `otelcol_processor_filter_logs_filtered` and
  `otelcol_processor_filter_datapoints_filtered`, with a `filter` label containing
  `unattributed`.

### Trusted senders

The collector cannot tell which pod a host-network pod is, because it does not have an address
of its own. The same goes for a machine outside the cluster. First check whether they need to
push at all: container logs and metrics of pods with the annotation `prometheus.io/scrape` are
collected without it.

To accept their pushes, give them a user name and a password, and a receiver that checks both:

```yaml
platformDestination:
  trustedSenders: [edge]  # user names
collectors:
  daemon:
    volumes:
      - name: push-users
        secret: {secretName: push-users}  # its key `htpasswd` has one `user:password` per line
    volumeMounts:
      - {name: push-users, mountPath: /etc/push-users, readOnly: true}
    config:
      extensions:
        basic_auth/push:
          htpasswd: {file: /etc/push-users/htpasswd}
      receivers:
        otlp/trusted:
          protocols:
            http:
              endpoint: 0.0.0.0:4319
              auth: {authenticator: basic_auth/push}
      service:
        extensions: [basic_auth/push]
        pipelines:
          metrics: {receivers: [otlp, otlp/trusted]}
          logs: {receivers: [otlp, otlp/trusted]}
```

- The senders push to port 4319 with the header `Authorization: Basic <base64 of user:password>`.
  OpenTelemetry SDKs read it from `OTEL_EXPORTER_OTLP_HEADERS`. Without TLS, the password is
  readable on the network; add `tls` to the receiver for senders outside the cluster.
- They must set `k8s.namespace.name` to the namespace that the data belongs to. Data that
  names a tenant namespace, or none, is dropped. All other data goes to
  `platformDestination`, so only give the password to senders of the platform.
- Their data gets no node name, because the collector cannot know their node. They can set
  `k8s.node.name` and `host.name` themselves.
- A known pod still belongs to its own namespace, also with a password.
- A list of trusted addresses would not be safe: with many network plugins, host-network pods
  appear with an address of the pod network, like a new tenant pod.

## How the backend sees the tenant

- `tenantHeaders` adds headers to every request, for example `X-Scope-OrgID` for Mimir and
  Loki.
- `tenantMetadata` adds request metadata for exporters that read it, for example a Kafka
  topic per tenant.
- Both are templates. They can use `{tenant}`, `{namespace}`, every named group of the
  pattern and every variable in `labels`. With a pattern that has no group `tenant`, `{tenant}`
  is the whole namespace name.
- Namespace names are lowercase; write `{tenant|upper}` for a backend that expects `ID001`.

New tenant namespaces need no config change and no restart.
