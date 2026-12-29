# Multiple platform exporters

- Replaced the single `platformExporter` object with the `platformExporters`
  list (values, schema, `templates/collector.yaml`, `templates/_config.tpl`).
  No compatibility alias: the chart is unreleased.
- Fan-out design: one shared filtered pipeline, multiple exporters. Caveat: in
  a single pipeline a slow or failing exporter can apply back-pressure to the
  others once its queue fills; enable `sending_queue` per exporter via
  `config` if backends have different reliability.
- Verified with `helm lint` and renders: empty list adds nothing; two
  exporters (otlp + prometheusremotewrite) render with correct names and
  config and are both attached to `metrics/platform`; missing selector,
  duplicate names, and missing `name` fail with actionable errors.
