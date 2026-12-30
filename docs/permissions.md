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

With `tenantNamespaceSelector.labels`, both collectors may also read namespaces.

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

## Tenant labels

With `tenantNamespaceSelector.labels`, the labels of a namespace decide who gets its data. The
chart therefore installs a ValidatingAdmissionPolicy (Kubernetes 1.30 or later). Creating a
namespace with one of these labels, and changing or removing one, needs the permission to
assign the tenant: the verb `assign` on `tenants` in the API group `hostel.io`. This resource
only exists in roles. To move a namespace, a user needs the permission for both tenants.

Cluster admins have it already. Give it to whatever else creates tenant namespaces, for
example the service account of your GitOps tool:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: assign-tenants}
rules:
  - apiGroups: [hostel.io]
    resources: [tenants]
    verbs: [assign]
    # resourceNames: [acme]  # only this tenant
```

Bind it with a ClusterRoleBinding, because namespaces are cluster-wide. Namespaces that had
the labels before the policy was installed are not checked.

`tenantNamespaceSelector.protectLabels: false` turns the policy off. Do this only if no tenant
can change namespaces, or if another policy protects the labels.
