# Tenant metrics path (header-based, runtime dynamic)

- New values: `tenantExporters` (list like `platformExporters`, entries become
  `<type>/tenant-<name>`), `tenantHeader` (default `X-Scope-OrgID`),
  `presets.tenantMetrics.enabled` (true on the daemon). Tenant ID rule
  documented on `tenantNamespaceSelector`.
- `metrics/tenant` pipeline (`templates/_multitenant.tpl`): same receivers and
  processors as `metrics`, plus before `batch`: `transform/tenant` (drops
  inbound `tenant.id`, derives it from the data point `namespace`, then from
  the resource `k8s.namespace.name`, which wins) and `filter/tenant` (drops
  non-tenant data points); after `batch`: `partitioning/tenant` (one request
  per tenant, `tenant_id` in request metadata) and `transform/tenant_cleanup`
  (removes `tenant.id`). Exporters get `auth: headers_setter/tenant`; if they
  batch in `sending_queue`, `partition.metadata_keys: [tenant_id]` is added.
- Render fails for: no tenant selector, `config.auth` (conflicts with the
  header extension), `config.wal` (remote-write WAL loses request metadata).
- Exporter list handling shared with the platform path
  (`collector.addExporters`); platform render unchanged.
- Collector image `otel/opentelemetry-collector-contrib:0.167.0`. In 0.167
  `prometheusremotewrite` is named `prometheus_remote_write` (old name still
  accepted as an alias).
- Validation (otelcol-contrib 0.167.0, local):
  - `helm lint`; full rendered config passes `validate`.
  - End to end with rendered processors, fake KSM (honor_labels) and OTLP
    input, capture backend recording headers: tenant `1234` received
    `hello-1234-dev` and `hello-1234-prd`; `5678` received `hello-5678` and
    a `hello-5678-prd` workload labelling data `namespace=hello-1234-dev`
    (resource wins); a `kube-system` data point with spoofed `tenant.id=1234`
    went to platform only; `tenant.id` never reached tenant backends; every
    request held one tenant with the matching header for both `otlp_http` and
    `prometheus_remote_write`; platform got only `kube-system`, `hello-team`
    (not matching the regex) and node series; no collector errors.
  - Prefix mode uses the full namespace name; the three failure cases fail
    with clear errors; default render changes only the collector image.
- Runtime dynamics: tenants are data, so adding or deleting tenant namespaces
  needs no config change and no restart.
- Open points:
  - OTLP-pushed data: resource `k8s.namespace.name` comes from
    `k8s_attributes` pod association, which a workload can influence via its
    own resource attributes (e.g. `k8s.pod.uid`). Harden association
    (connection-based) before trusting OTLP pushes for tenant routing.
  - Many tenants per node means many small requests; consider exporter
    `sending_queue.batch` (partitioned automatically).
  - Unknown tenants: handled by the backend (e.g. Mimir accepts any tenant ID
    by default); decide whether the backend should restrict tenant IDs.
  - Operator 0.162 managing collector 0.167 not verified in a cluster.
