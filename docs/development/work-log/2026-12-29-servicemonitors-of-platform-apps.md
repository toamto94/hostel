# ServiceMonitors of platform apps

- Need (Tom): a team running a platform app adds a labelled ServiceMonitor and
  hostel picks it up, without a scrape config or a list of namespaces.
- One option, `platformMonitors`, off by default: it needs Kubernetes 1.30 and a
  tenant pattern and starts an extra service. It switches on the target allocator
  and the admission policy together, so nobody gets one without the other.
- `allowNamespaces`, `denyNamespaces` and the namespace selectors cannot express a
  name pattern. The `ValidatingAdmissionPolicy` can: CEL `matches` is RE2, like the
  routing, and uses the same regex helper. It covers all four monitor kinds,
  although only ServiceMonitors are picked up.
- The policy alone leaves a gap: monitors that existed before it stay, and Helm
  creates it after the collector. A default scrape class therefore drops all
  targets of monitors from tenant namespaces. It reads the monitor's namespace from
  `__tmp_prometheus_job_name`, an internal label of the Prometheus Operator library
  (checked in v0.94.1), because `job` is already the service name at that point.
  The end-to-end test covers it, so an upstream change would be noticed.
- `denyFSAccessThroughSMs` is always on. Otherwise a monitor can send the
  collector's service account token to its target.
- `label` is a string, because Helm would merge a map with the default label.
- Setting `serviceMonitorSelector` as well fails the render.
- Validated: render tests, and an end-to-end test in a kind cluster (Kubernetes
  1.37.0, target allocator 0.162.0 built from source): platform monitor arrives in
  the platform backend; tenant monitor is rejected; created while the policy was
  off, it is accepted but has no targets and no data arrives anywhere.
  By hand: monitors with `bearerTokenFile` or `caFile` are ignored.
  Not tested: a real cert-manager, monitors with credentials from a Secret.
