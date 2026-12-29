# Counters of dropped data in the platform backend

- Before: nothing scraped the collectors, and after a fresh install their metrics were
  on localhost only. Cause: the operator's webhook adds the address `0.0.0.0`, but it
  does not run yet when Helm creates the collectors, and its failure is ignored. A
  later change of the collector adds the address. Both cases reproduced in kind by
  creating a collector (server-side dry run) with and without the operator.
- Now `defaultCRConfig.config` sets the address, and the new preset
  `prometheus.collectors` of the `daemon` scrapes the collectors on its own node.
  Scraping instead of pushing (OTLP reader), because it needs no second path past the
  tenant routing and shows with `up` when a collector does not answer.
- `target_info` of these scrapes is dropped: its random `service_instance_id` replaced
  `instance`, so every restart would have started new series.
- About 155 series per collector pod in the kind cluster.
- `docs/alerts.yaml`: failure counters are only created by the first failure, so
  `increase` alone misses a single loss. The expressions also match new series.
- The counters are per exporter, not per tenant. Partial success responses of a backend
  count as sent (exporter source, 0.167.0), so they raise no alert.
- Validated: render and routing tests; end-to-end tests in a kind cluster, including a
  tenant without a destination and a sample that Mimir refuses. The rules were loaded
  into the ruler of Mimir 3.2.7, where the one for refused data fired. Names and labels
  of the queue and memory counters were checked with the real Collector, but those two
  failures were not provoked in the cluster. Not tested: backends that add `_total`, `mimirtool`.
