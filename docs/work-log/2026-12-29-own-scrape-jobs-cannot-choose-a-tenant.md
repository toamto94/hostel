# Own scrape jobs cannot choose a tenant

- Reproduced with the real 0.167.0 Collector. Through an own scrape job or a monitor, data
  reached another tenant's backend by
  - a `namespace` label on the page of a pod outside the tenant namespaces, or of a target
    without Kubernetes metadata;
  - `target_info{"k8s.namespace.name"="..."}` on the page: the receiver copies these labels
    over the namespace that the service discovery found;
  - `metricRelabelings` that turn any series into such a `target_info`;
  - static target labels named `__meta_kubernetes_namespace` (`ScrapeConfig`, `Probe`).
- Own receivers now run through the pipeline `metrics/scraped`. Its filter
  `filter/claimed-namespace-metrics` drops series whose `namespace` label names a tenant
  unless the scraped pod is in a tenant namespace. In that case the pod's namespace already
  wins over the label. A `forward/scraped` connector hands the rest to the platform and
  tenant paths. Collectors without own receivers do not get the pipeline.
- `labeldrop` of `k8s\..+` comes last in each own job, and is in the scrape class for monitors.
- Monitors in tenant namespaces are dropped for every target allocator setup, not only for
  `platformMonitors`. The first plan was to take the tenant from the scraped pod for them
  too. That is not possible: the rules of a monitor run after those of the scrape class
  (checked in the Prometheus Operator library v0.94.1), so they can put back the `k8s.*`
  labels. The option of that library that enforces a namespace label cannot be set through
  the target allocator (0.162.0). Tenants can use the scrape annotation.
- `presets.tenantMetrics.trustedReceivers` (empty by default) is for jobs that report on
  other namespaces, e.g. an own kube-state-metrics. Rejected: trusting all static jobs,
  because they can scrape apps too; no exception at all, because an own kube-state-metrics
  could not feed tenants any more. **To confirm by Tom at review**, like the monitors.
- Monitors and own jobs in platform namespaces are trusted as far as their author goes: they
  can still rewrite labels on purpose. Only the scraped app is not trusted.
- Validated: render tests, routing tests with the real Collector for own jobs. The
  cluster test (runs on the pull request) covers the real target allocator through
  `platformMonitors`: a tenant's monitor, and a platform app whose page claims a tenant.
  An own `targetAllocator` setup gets the same scrape class and is only checked by
  rendering.
- Not covered: receivers that the `annotationDiscovery` preset creates from pod annotations
  (off by default).
