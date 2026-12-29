# First cluster run: kind test cluster

- Added `tests/kind`: kind cluster with three workers, two Loki and two Mimir
  endpoints (dev and prod, multi-tenancy on), Grafana, tagged probe apps in six
  namespaces, and `verify.py` (64 routing checks). Usage and expected routing:
  `tests/kind/README.md`.
- Requested by Tom: two endpoints each, tenants sharing nodes, tagged apps and
  Grafana. Platform data uses the prod endpoints under org `platform`, so two
  endpoints per signal are enough.
- Validated on Linux amd64 with kind 0.33.0, Kubernetes 1.37.0, operator
  0.162.0, collector 0.167.0; installed with Helm 3.19 and Helm 4.3, the latter
  from an empty cluster. 64 of 64 checks pass once the apps have been running
  for more than a minute. Not run on macOS or arm64.
- Works in a cluster: container logs, OTLP, cAdvisor, kube-state-metrics,
  tenants without a destination are dropped, collectors run under the older
  operator.
- Bugs found, not fixed:
  1. The first OTLP push of a new pod arrives before `k8s_attributes` knows the
     pod. The data gets the collector's own namespace and reaches the platform
     org. Seen for every restarted probe pod. The fix needs a decision on
     pushed data that cannot be attributed.
  2. `prometheus/pod_annotations` overwrites `job` with an empty value for pods
     without an `app.kubernetes.io/name` label; the collector then drops the
     whole scrape.
  3. The chart default needs cert-manager; a plain install fails without it.
- Also seen: Mimir rejects some `target_info` samples as out of order. The
  kubelet and cAdvisor jobs share `job` and `instance`, which probably causes
  it. Collectors have no toleration for control-plane nodes, so logs and
  metrics of those nodes are not collected by default.
