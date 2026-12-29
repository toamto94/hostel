# Own role for every service account

- Before: one ClusterRole from the upstream chart, shared by all collectors and the
  target allocator. It could read all Secrets, change every Lease in the cluster
  (including those of the nodes and the control plane) and, before Kubernetes 1.33,
  use `nodes/proxy`, which also allows running commands in pods.
- Now `templates/_rbac.tpl` derives the rules from the final config of each collector.
  Only components that a pipeline or the service uses count. Deriving them from the
  presets, as upstream does, would miss components that users configure themselves.
- The leader election lease moved to a Role in its namespace, limited by name.
- The bindings have new names, because Kubernetes does not allow changing the role of an
  existing binding. The upgrade from the old chart worked in kind.
- Conditions come from the source of the 0.167.0 components. The API server's audit log
  in a kind cluster showed that the collectors use nothing else.
- Target allocator and Secrets: it watches Secrets of its own namespace, but hands their
  content out only over mTLS, which the chart does not set up. The namespace also holds
  the webhook key and the Helm release with all values. So no access; the price is a
  repeated "forbidden" error in its log and up to 15 s more at start. The operator also
  prints warnings about missing rules, partly also with the old role.
- Kubelet certificates: new `presets.kubeletTLS`, for the kubelet and cAdvisor scrapes
  and `kubelet_stats`. The default still accepts any certificate, because kubeadm and
  kind create self-signed ones and the metrics would be lost. The risk is limited: the
  token goes to the collector's own node, not over the network. Going through the API
  server instead would need `nodes/proxy`.
- Not changed: roles of the operator, kube-state-metrics and OpAMP bridge.
- Validated: render and routing tests; end-to-end tests in a kind cluster (Kubernetes
  1.37.0); by hand `kubeletMetrics` and `clusterMetrics`, and kubelet verification with
  `serverTLSBootstrap` and approved certificates (all targets up), and with a wrong CA
  (`x509: certificate signed by unknown authority`). Not tested: managed clusters,
  OpenShift, Kubernetes before 1.33, `k8s_observer`.
