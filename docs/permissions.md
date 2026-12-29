# Permissions

What the collectors may read in the cluster, and how to check the kubelet's certificate.

Each collector and the target allocator has its own ClusterRole. The chart derives
the rules from the components in the collector's config, and nothing may read
Secrets. By default:

| Service account | May read | Why |
| --- | --- | --- |
| `daemon` | pods, its node, events, kubelet metrics, the `kube-system` namespace | pod attributes, service discovery, events, cluster ID |
| `logs` | pods, its node, the `kube-system` namespace | pod attributes, cluster ID |
| target allocator (`platformMonitors`) | monitors, services, endpoints, pods, nodes, namespaces | finding scrape targets |

"Its node" is what they read; Kubernetes cannot limit the permission to one node. The
only write access is the leader election lease of `daemon` in the release namespace.

The chart knows `k8s_attributes`, `resource_detection`, `k8s_objects`, `k8s_events`,
`k8s_cluster`, `kubelet_stats`, `prometheus`, `k8s_observer` and
`k8s_leader_elector`. If you add another component that uses the Kubernetes API, add
its rules to `clusterRole.rules`; they apply to all collectors.

By default hostel does not check the certificate of the kubelet, because most clusters
use self-signed ones. The connection stays on the node. If your cluster signs them
(kubelet option `serverTLSBootstrap`, or your provider does), switch the check on:

```yaml
defaultCRConfig:
  presets:
    kubeletTLS:
      insecureSkipVerify: false
      # caFile: /path/ca.crt  # if it is not the CA in the service account
```

With a wrong setting, kubelet and cAdvisor metrics are missing and the `daemon`
collector logs `failed to verify certificate`.
