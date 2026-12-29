# No collector node on pushes without a known pod

- Pushed metrics and logs from host-network pods or from outside the cluster got the
  node of the collector that received them.
- The sender's node cannot be derived. The service leads host-network pods to the
  collector on their own node, but not if they use a pod address or the headless
  service, and address translation can make an outside sender look like a node.
- So without a known pod, `transform/pushed-node-*` removes the `host.*` and
  `k8s.node.*` attributes that `resource_detection` added and keeps those the sender
  set. `k8s.node.name` is now accepted from such senders, unverified like their
  namespace. Known pods still cannot choose their node.
- Consequence: host-network pods on the collector's node lose a node name that was
  usually right, unless they set it.
- Not changed: their client address as `k8s.pod.ip`, and traces.
- Validated: routing tests with the real 0.167.0 Collector, which fail on the old chart.
