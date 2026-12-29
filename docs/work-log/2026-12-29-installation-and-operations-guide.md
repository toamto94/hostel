# Installation and operations guide

- Added `docs/operations.md`: install, upgrade, uninstall, add and remove tenants,
  find missing data. Settings stay in the chart README; the guide links to them.
- Removing a tenant whose namespace stays: a destination with the `nop` exporter.
  Narrowing the selector instead would send the data to the platform backends.
- Checked in a kind cluster (Kubernetes 1.37.0, Helm 3.19): install, uninstall and
  reinstall, the diagnosis commands, the `nop` destination, a login header from a
  Secret, tolerations for control plane nodes, the error messages for a wrong host,
  a wrong path and a missing header, and a namespace that misses the pattern.
  Not checked: Pod Security Standards, the 5 minute retry limit, backends with a login.
- Found: the collectors serve their own metrics on localhost only, so the
  `*-collector-monitoring` services lead nowhere and nothing collects the counters
  of dropped data. Alerts on them need a chart change.
