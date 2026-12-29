# Platform metrics path

- Challenged and rejected the `defaultCRConfig` approach (see "Platform metrics
  path"); implemented `platformExporter`, `presets.platformMetrics`, and the
  selector helper instead.
- Changed: `charts/hostel/values.yaml`, `values.schema.json`,
  `templates/collector.yaml` (passes `tenantNamespaceSelector` and
  `platformExporter` to the config context), `templates/_config.tpl`.
- Validation:
  - `helm lint` passed. Default render (empty endpoint) adds no platform
    components.
  - Prefix and regex renders produce the expected pipeline and filter. Invalid
    regex, unknown `matchType`, and a missing metrics pipeline fail with clear
    errors.
  - `otelcol-contrib` 0.162.0 `validate` parsed the full rendered config. The
    pipeline build then stopped on local-only prerequisites (no service-account
    token, Linux-only `host_metrics`, no Kubernetes API), not on the new
    components.
  - End to end on the same binary with the rendered `filter/platform` and regex
    `hello-\d{4}`: dropped resource `hello-1234` and the `hello-1234` data point
    inside a mixed cAdvisor-style metric; kept `hello-team`, `x-hello-1234`,
    `kube-system`, and metrics without a namespace.
- Not validated in a real cluster yet.
- Follow-up review fix: an endpoint without a tenant selector previously
  produced an unfiltered `metrics/platform` pipeline. The render now fails in
  that case. Verified with `helm lint` and renders: default (no endpoint) adds
  nothing; endpoint without selector fails with an actionable error; endpoint
  with prefix adds `filter/platform`; preset disabled adds nothing.
- Resume with the tenant metrics routing design (see `docs/design.md`).
