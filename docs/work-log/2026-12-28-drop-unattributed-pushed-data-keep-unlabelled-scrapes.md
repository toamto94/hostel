# Drop unattributed pushed data, keep unlabelled scrapes

- Decision (Tom): pushed data that cannot be tied to a pod is dropped and
  counted, on both paths. Rejected: a separate destination, and keeping it on
  the platform path.
- `addUnattributedFilter` (`_multitenant.tpl`) adds
  `filter/<path>-unattributed-<signal>` directly after `k8s_attributes`, before
  `resource_detection` adds the collector's namespace. Pushed data is recognised
  by `otelcol.client.addr`, which scrapes, events and log files do not have
  (verified with 0.167.0). Counters: `otelcol_processor_filter_logs_filtered`
  and `otelcol_processor_filter_datapoints_filtered`, label `filter`.
- Consequence: the first pushes of a new pod are lost, also for platform pods.
  Host-network and external senders must set `k8s.namespace.name` themselves.
- `regex: (.+)` on the `job` rule in `_config.tpl` and
  `daemon_scrape_configs.yaml`: pods without `app.kubernetes.io/name` keep
  their metrics. This is an upstream bug; an upstream fix would remove the delta.
- Tests: the two `xfail` marks are gone; the kind probes no longer set the
  label, and the end-to-end checks include the time while pods start.
- Not solved: a sender that claims another namespace or pod in its resource
  attributes is still believed.
