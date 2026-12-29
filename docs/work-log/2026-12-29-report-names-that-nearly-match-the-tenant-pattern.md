# Report names that nearly match the tenant pattern

- New `tenantNamespaceSelector.nearMiss`: a looser regex (`pattern`) and `action`
  `warn` (default) or `drop`. Off without a pattern; the config is then unchanged.
- The `count` connector reads the platform pipeline after the tenants are removed, so
  the regex may match tenants, too. It counts items per namespace, and `debug/near-miss`
  logs only names and numbers. The counts are not sent to a backend: they are delta sums,
  which Prometheus-compatible backends reject by default.
- `drop` splits the pipeline with a `forward` connector, so that `filter/near-miss-*`
  drops and counts the data after `count` has seen it.
- Two traits of `count` 0.167.0 (source): it also counts all metrics unless `metrics`
  has an entry of its own, and it sends an empty request when nothing matched.
- Validated: render tests and routing tests with the real 0.167.0 Collector. Not run in
  a cluster.
