# Collect from control plane nodes

- New `presets.controlPlaneNodes`, on for `daemon` and `logs`, adds the control plane
  taint to the collector's tolerations. A preset instead of a default list, because a
  list in `collectors.<name>` would replace the user's `defaultCRConfig.tolerations`.
- Only `NoSchedule`; distributions with other taints (e.g. `NoExecute`) need their own
  tolerations. Metrics of etcd, the scheduler and the controller manager are not covered.
- Validated: render and routing tests; in kind (Kubernetes 1.37.0) container logs, kubelet,
  cAdvisor and node-exporter metrics of the control plane node reach the platform backend
  (new end-to-end test), and switching it off removes both collectors from that node.
