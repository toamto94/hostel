# Decide the tenant once

- First of two changes for tenants by namespace label. No values change.
- Before, `<signal>/platform` and `<signal>/tenant` both started from all data, and each
  filtered out what belonged to the other one. That is safe while both use the same fixed
  pattern. With labels, each of them would follow the Kubernetes API on its own. They could
  disagree for a moment, and tenant data could reach the platform or be lost.
- Now `<signal>/entry` identifies the namespace, sets `hostel.*`, and the connector
  `routing/<signal>` sends each item one way. The connector's default is the tenant path,
  where data without a tenant is dropped, so an unexpected case cannot reach the platform.
- The other processors of the pipeline (`resource_detection`, `queue_batch`, own ones) run
  after the routing. So own processors still cannot change the decision.
- A collector with only platform or only tenant destinations gets no `entry` pipeline and no
  connector. Its single pipeline decides and filters.
- `transform/tenant-*` now uses `error_mode: propagate`, because the platform path depends on
  it, too: data without a decision is rejected instead of passed on.
- Pushed metrics from a platform pod whose `namespace` label names a tenant were dropped by
  the two filters together. `filter/claimed-namespace-metrics` does that now and counts it.
  The same filter covers own scrape jobs: `metrics/scraped` only marks their data now, so the
  rule is in one place.
- Fewer Kubernetes watches: in the test values the `daemon` collector has 5 instead of 9
  `k8s_attributes` processors, and the `logs` collector 1 instead of 2. Each one watches the
  pods of its node.
- The counter `filter/tenant-unattributed-*` keeps its name, because the example alert uses it.
- Validated: render tests, and routing tests with the real 0.167.0 Collector. The cluster test
  runs on the pull request. Not measured: memory and CPU.
