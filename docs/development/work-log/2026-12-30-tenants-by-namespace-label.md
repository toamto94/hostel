# Tenants by namespace label

- Second of two changes, on top of "Decide the tenant once". New values:
  `tenantNamespaceSelector.labels` (variable to label key) and `protectLabels`. Without
  `labels`, the rendered configuration does not change.
- The name wins over a label, because a name can never change. A label only fills gaps.
- `<signal>/entry` reads the labels with `k8s_attributes` processors of its own. The main one
  cannot do it: annotations of a pod can set any attribute there, and it looks up only the
  source of the data. The namespace that a series is about (kube-state-metrics, kubelet,
  cAdvisor) is a label of the data point, so the series are grouped by it, looked up and put
  back.
- The label `kubernetes.io/metadata.name`, which every namespace has, tells "no tenant label"
  from "namespace not known". Data of an unknown namespace is dropped, because it could belong
  to a tenant.
- `wait_for_metadata_timeout` is 24 h on purpose. With the default of 10 s, Collector 0.167.0
  hangs forever if the Kubernetes API is down when it starts: it blocks while it reports the
  error. With the long limit it starts as soon as the API is back.
- The admission policy asks for the verb `assign` on `tenants.hostel.io`, a resource that only
  exists in roles. So existing RBAC tools work, and a permission can be limited to one tenant.
  It covers `namespaces/status` and `namespaces/finalize`, because both can change labels.
- `platformMonitors`: the target allocator ignores monitors from namespaces with the tenant
  label by namespace selectors, because its relabeling does not see labels of the namespace.
- Rejected: a separate setting for each variable, a label that wins over the name (whoever may
  change labels could move data of a named tenant), and passing data of unknown namespaces to
  the platform.
- Found by the tests: OTTL treats two missing attributes as equal, which added empty `hostel.*`
  labels to platform metrics. The statements now check for a namespace first.
- Validated: render, permission and routing tests with the real Collector (180 tests), among
  them container CPU and memory metrics, forged attributes, and missing, empty and
  contradicting labels. In a kind cluster with Kubernetes 1.37, all 11 cluster tests,
  including a tenant found only by its labels, its ServiceMonitor, and the admission policy.
- Not tested: many namespaces, and memory use. Each lookup keeps all namespaces in memory: 1
  for logs, 2 for metrics.
- Open: with a first deployment by GitOps, namespaces and the policy can arrive in any order.
  Labels set before the policy exists are not checked.
