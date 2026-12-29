# Keep the collector's own pod out of other data

- Found in Tom's kind cluster and reproduced in another one: container logs had the
  collector's `k8s.pod.ip`, Kubernetes events its pod, node and host name. Pushed data
  and annotated pods also had the wrong `k8s.pod.ip`; node exporter, kubelet and
  cAdvisor metrics had the collector's pod and namespace (visible in `target_info`).
- Cause: `OTEL_RESOURCE_ATTRIBUTES` describes the collector's own pod, and the `env`
  detector of `resource_detection` adds each of these attributes to data without it.
  `k8s_attributes` did not extract `k8s.pod.ip`, so that one was always wrong.
- Fix: the `env` detector excludes `k8s.pod.name`, `k8s.pod.ip` and
  `k8s.namespace.name` (values can override it), and `kubernetesAttributes` extracts
  `k8s.pod.ip`. The environment variable is unchanged.
- The node attributes stay, because the collectors read logs and scrape on their own
  node. Events and objects come from the whole cluster through one collector, so
  `transform/objects-node` removes node and host again. It recognises them by the
  scope name of `k8s_objects`. The pod or node an event is about is in its body.
- Consequences: `target_info` of node exporter, kubelet and cAdvisor has no pod and
  namespace any more. The first log lines of a new pod can lack `k8s.pod.ip`.
- Not solved: pushes without a known pod (host network, outside the cluster) still get
  the node of the collector that receives them, and their client address as `k8s.pod.ip`.
- Validated: routing tests with the real 0.167.0 Collector, which fail on the old
  chart, and the end-to-end tests in a kind cluster.
