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

A host-network pod has the address of its node, so the collector cannot tell which pod it is.
The same goes for a machine outside the cluster. To accept their data, list their networks:

```yaml
platformDestination:
  trustedSenders:
    - 10.0.0.0/16  # e.g. the network of the nodes
```

- They must set `k8s.namespace.name` to the namespace that the data belongs to. Data that
  names a tenant namespace, or none, is dropped. All other data goes to
  `platformDestination`.
- **Everyone in these networks can write any platform namespace.** With the network of the
  nodes, that includes tenants whose pods may use the host network, so forbid that, for
  example with Pod Security Admission (`baseline`).
- **Never list the pod network.** A new tenant pod could then push forged platform data until
  the collector knows it.
- The collector must see the real address. If a load balancer or NAT is in between, it sees
  that address instead.
- Their data gets no node name, because the collector cannot know their node. They can set
  `k8s.node.name` and `host.name` themselves.

## How the backend sees the tenant

- `tenantHeaders` adds headers to every request, for example `X-Scope-OrgID` for Mimir and
  Loki.
- `tenantMetadata` adds request metadata for exporters that read it, for example a Kafka
  topic per tenant.
- Both are templates. They can use `{tenant}`, `{namespace}` and every named group of the
  pattern. Without a group `tenant`, `{tenant}` is the whole namespace name.
- Namespace names are lowercase; write `{tenant|upper}` for a backend that expects `ID001`.

New tenant namespaces need no config change and no restart.
