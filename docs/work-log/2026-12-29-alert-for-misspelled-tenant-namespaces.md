# Example alert for misspelled tenant namespaces

- `docs/alerts.yaml` has a new alert, `HostelTenantNamespaceMisspelled`. It uses what
  `debug/near-miss` has sent, which works for both actions, `warn` and `drop`. It needs
  `tenantNamespaceSelector.nearMiss.pattern`; without it the counter does not exist and
  the alert stays silent.
- Rejected: `filter/near-miss-*`, because it only counts with `drop`. A label with the
  namespace is not possible, because the collector's counters do not have it; the names
  are in the log.
- The kind test values now set a near-miss pattern (action `warn`).
- Validated in a kind cluster: the expression is empty without such a namespace and holds
  after creating `id001-shop-dve`, and the command in the operations guide lists that name.
  All other end-to-end tests pass with the new pattern. Not tested in the cluster: `drop`.
