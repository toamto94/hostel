# Routing

Which tenant data belongs to, where it goes, and when it is dropped.

## Where data goes

For metrics and logs separately:

1. If the namespace matches `tenantNamespaceSelector` (a prefix, or a regex that must match
   the whole name), it is a tenant namespace. Its data goes to the first entry in
   `tenantDestinations` that matches.
2. Tenant data is dropped and counted if no entry matches, or if the matching entry has no
   exporter for the signal. It never goes to the platform backends.
3. Everything else goes to `platformDestination`: data of the other namespaces, and data
   without a namespace, such as node metrics.

A **misspelled tenant name** does not match, so it counts as a platform namespace. hostel can
report such names, see [Report misspelled names](operations.md#report-misspelled-names).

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
- Both are templates. They can use `{tenant}`, `{namespace}` and every named group of the
  pattern. Without a group `tenant`, `{tenant}` is the whole namespace name.
- Namespace names are lowercase; write `{tenant|upper}` for a backend that expects `ID001`.

New tenant namespaces need no config change and no restart.
