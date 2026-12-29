# Prometheus-native infrastructure metrics

- Daemon collector now uses `presets.prometheus.*` instead of
  `daemon_scrape_configs.yaml` (`scrape_configs_file: ""`): `nodeExporter`,
  `cadvisor`, `podAnnotations` (upstream presets) plus two fork presets in
  `templates/_multitenant.tpl`:
  - `kubelet`: kubelet `/metrics` (e.g. `kubelet_volume_stats_*`, replacing
    what `kubeletMetrics` provided); adds `metrics_path="/metrics"` so its `up`
    series does not collide with the cAdvisor job (same job and instance).
  - `kubeStateMetrics`: pod discovery restricted to the KSM namespace, the
    local node, and the chart's KSM labels, so it is scraped exactly once
    without a target allocator and tenant pods cannot impersonate it.
    `honor_labels: true` keeps KSM's object `namespace` label.
- Disabled `kubeletMetrics`, `hostMetrics`, `clusterMetrics` on the daemon.
- `kubeStateMetrics.enabled` and `nodeExporter.enabled` default to `true`;
  their ServiceMonitors are disabled. KSM `collectors` exclude secrets,
  configmaps, leases, CSRs and webhook configurations, so KSM has no Secret
  RBAC. Note: this list replaces the subchart default and must be reviewed when
  the KSM subchart is upgraded.
- Using an existing cluster KSM/node-exporter: disable the subchart and set
  `presets.prometheus.kubeStateMetrics.namespace` / `labelSelector` (and
  `nodeExporter.port` if needed).
- Hook points in upstream files: one call in `_config.tpl`, the
  `kubeStateMetricsNamespace` argument in `collector.yaml`, preset defaults in
  `values.yaml`, and two schema entries.
- Validation:
  - `helm lint` passes; default render has KSM and node-exporter without
    ServiceMonitors and without `k8s_cluster`, `hostmetrics`, `kubeletstats`.
  - `metrics/platform` includes all five Prometheus receivers.
  - `otelcol-contrib` 0.162.0 `validate`: full config parses; with only the
    Kubernetes-API-dependent upstream components removed (`k8s_api` detector,
    `k8s_attributes`, `k8s_objects`, leader elector) the pipelines build.
  - Functional run on 0.162.0: fake KSM output scraped with
    `honor_labels: true` through the rendered `filter/platform`: `hello-team`
    series dropped, `kube-system` series kept with KSM's own namespace even
    when the target carried a conflicting `namespace` label, node series kept.
  - Non-daemonset collector with the new presets fails with a clear error;
    disabling both subcharts renders.
- Known gaps (not addressed):
  - Upstream `cadvisor` preset has no `metrics_path` label, so
    kubernetes-mixin cAdvisor queries (`metrics_path="/metrics/cadvisor"`)
    need adjusting or a fork change.
  - Kubelet scrapes use `insecure_skip_verify: true` (upstream pattern).
  - The upstream collector ClusterRole grants read on Secrets; review for
    least privilege.
- Not validated in a real cluster.
