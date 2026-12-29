# Take the tenant of pushed data from the connection

- Reproduced with the real 0.167.0 Collector and `k8s_attributes` against a fake
  Kubernetes API. A pod reached another tenant's backend by
  - setting `k8s.namespace.name`: `k8s_attributes` never overwrites attributes;
  - setting another pod's `k8s.pod.uid`, `k8s.pod.ip` or name: the pod
    association looks at them before the connection;
  - its own annotation `resource.opentelemetry.io/k8s.namespace.name`
    (`otel_annotations: true`), which replaces the extracted namespace even when
    the connection identifies the pod;
  - `target_info{"k8s.namespace.name"="..."}` on a scraped page: the Prometheus
    receiver copies these labels over the discovered resource attributes;
  - a data point label `namespace`, if pushed from a non-tenant namespace.
- Fix for pushed data: `addPushedIdentity` (`_multitenant.tpl`, replaces
  `addUnattributedFilter`) puts four processors first, see its comment. Moving
  `connection` to the top of the pod association is not enough, because of the
  first and third point. The separate `k8s_attributes/connection` extracts only
  the namespace, so no label or annotation setting can influence it. Collectors
  that receive no pushed data (`logs`) do not get these processors.
- Cost: four more pod watches per node, limited to the node's own pods.
- Fix for scraped pods: `labeldrop` of `k8s\..+` in the annotated pods job.
- The `namespace` data point label only counts on scraped metrics.
- Senders without a known pod may claim a non-tenant namespace, not a tenant one.
- Consequence: a gateway that forwards data of other pods to the daemon is seen
  as the sender of all of it. Trusted forwarders would need a new setting.
- `delete_key` removes only the first of two equal OTLP keys; use
  `delete_matching_keys` for anything security relevant.
- Not covered: custom scrape configs and tenant ServiceMonitors (`target_info`,
  `honorLabels`); a pod's first pushes from an address that a finished pod
  still holds in the API; traces, which have no tenant path.
