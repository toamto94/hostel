{{/*
RBAC of the collectors and target allocators (hostel only). Every service account
gets its own roles. The rules follow from the final collector config: a component that
no pipeline or service uses grants nothing. Components that are not listed here need
`clusterRole.rules`.
*/}}

{{/*
Roles and bindings of one collector and its target allocator. Must be included after
"opentelemetry-kube-stack.config", which leaves the final config in the collector.
Args: root, merged (the context of the config template), fullname.
*/}}
{{- define "opentelemetry-kube-stack.collector.rbac" -}}
{{- $root := .root }}
{{- $collector := .merged.collector }}
{{- if and $root.Values.clusterRole.enabled $collector.clusterRoleBinding.enabled }}
{{- $namespace := include "opentelemetry-kube-stack.namespace" $root }}
{{- $config := tpl (toYaml $collector.config) .merged | fromYaml }}
{{- $labels := include "opentelemetry-kube-stack.labels" $root }}
{{- $prefix := .fullname }}
{{- with $root.Values.clusterRole.name }}
{{- $prefix = printf "%s-%s" . $.fullname }}
{{- end }}
{{- $extraRules := $root.Values.clusterRole.rules | default list }}
{{- $rules := include "opentelemetry-kube-stack.collector.clusterRules" (dict "config" $config "collector" $collector "root" $root) | fromYamlArray }}
{{- include "opentelemetry-kube-stack.rbac.clusterRole" (dict "name" (printf "%s-collector" $prefix) "labels" $labels "namespace" $namespace "serviceAccount" ($collector.serviceAccount | default (printf "%s-collector" .fullname)) "rules" (concat $rules $extraRules)) }}
{{- include "opentelemetry-kube-stack.collector.leaseRoles" (dict "name" (printf "%s-collector" $prefix) "labels" $labels "namespace" $namespace "serviceAccount" ($collector.serviceAccount | default (printf "%s-collector" .fullname)) "config" $config) }}
{{- if dig "targetAllocator" "enabled" false $collector }}
{{- $rules = include "opentelemetry-kube-stack.targetAllocator.clusterRules" (dict "config" $config "collector" $collector) | fromYamlArray }}
{{- include "opentelemetry-kube-stack.rbac.clusterRole" (dict "name" (printf "%s-targetallocator" $prefix) "labels" $labels "namespace" $namespace "serviceAccount" (dig "targetAllocator" "serviceAccount" "" $collector | default (printf "%s-targetallocator" .fullname)) "rules" (concat $rules $extraRules)) }}
{{- end }}
{{- end }}
{{- end }}

{{- define "opentelemetry-kube-stack.rbac.clusterRole" -}}
{{- if .rules }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: {{ .name }}
  labels:
    {{- .labels | nindent 4 }}
rules:
  {{- toYaml .rules | nindent 2 }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: {{ .name }}
  labels:
    {{- .labels | nindent 4 }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: {{ .name }}
subjects:
- kind: ServiceAccount
  name: {{ .serviceAccount | quote }}
  namespace: {{ .namespace }}
{{- end }}
{{- end }}

{{/*
Leader election writes one lease. A cluster-wide rule would also cover the leases of
the nodes and of the control plane. `create` cannot be limited by name.
*/}}
{{- define "opentelemetry-kube-stack.collector.leaseRoles" -}}
{{- $leases := dict }}
{{- range $name := dig "service" "extensions" list .config }}
{{- if eq (splitList "/" $name | first) "k8s_leader_elector" }}
{{- $elector := dig "extensions" $name dict $.config | default dict }}
{{- /* An environment variable can only be the collector's own namespace. */}}
{{- $namespace := ternary $.namespace $elector.lease_namespace (contains "${" $elector.lease_namespace) }}
{{- $_ := set $leases $namespace (append (get $leases $namespace | default list) $elector.lease_name) }}
{{- end }}
{{- end }}
{{- range $namespace, $names := $leases }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: {{ $.name }}
  namespace: {{ $namespace }}
  labels:
    {{- $.labels | nindent 4 }}
rules:
  - apiGroups: [coordination.k8s.io]
    resources: [leases]
    verbs: [create]
  - apiGroups: [coordination.k8s.io]
    resources: [leases]
    resourceNames: {{ $names | uniq | sortAlpha | toJson }}
    verbs: [get, update]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: {{ $.name }}
  namespace: {{ $namespace }}
  labels:
    {{- $.labels | nindent 4 }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: {{ $.name }}
subjects:
- kind: ServiceAccount
  name: {{ $.serviceAccount | quote }}
  namespace: {{ $.namespace }}
{{- end }}
{{- end }}

{{/*
Turns {"<verbs>": {"<group>": {"<resource>": true}}} into a sorted list of rules.
*/}}
{{- define "opentelemetry-kube-stack.rbac.rules" -}}
{{- $rules := list }}
{{- range $verbs, $groups := . }}
{{- range $group, $resources := $groups }}
{{- $rules = append $rules (dict "apiGroups" (list $group) "resources" (keys $resources | sortAlpha) "verbs" (splitList "," $verbs)) }}
{{- end }}
{{- end }}
{{- $rules | toYaml }}
{{- end }}

{{/*
Adds resources, written as "<group>/<resource>", to the map of the template above.
Args: access, verbs (comma separated), resources.
*/}}
{{- define "opentelemetry-kube-stack.rbac.allow" -}}
{{- $groups := get .access .verbs | default dict }}
{{- range .resources }}
{{- $group := splitList "/" . | first }}
{{- $resources := get $groups $group | default dict }}
{{- $_ := set $resources (trimPrefix (printf "%s/" $group) .) true }}
{{- $_ := set $groups $group $resources }}
{{- end }}
{{- $_ := set .access .verbs $groups }}
{{- end }}

{{/*
Resources that Prometheus service discovery reads for one `kubernetes_sd_configs`
entry, as a list of "<group>/<resource>".
*/}}
{{- define "opentelemetry-kube-stack.rbac.serviceDiscovery" -}}
{{- $byRole := dict
  "node" (list "/nodes")
  "pod" (list "/pods")
  "service" (list "/services")
  "endpoints" (list "/endpoints" "/services" "/pods")
  "endpointslice" (list "discovery.k8s.io/endpointslices" "/services" "/pods")
  "ingress" (list "networking.k8s.io/ingresses")
}}
{{- $resources := get $byRole (.role | default "" | lower) | default list }}
{{- if dig "attach_metadata" "node" false . }}{{- $resources = append $resources "/nodes" }}{{- end }}
{{- if dig "attach_metadata" "namespace" false . }}{{- $resources = append $resources "/namespaces" }}{{- end }}
{{- $resources | toYaml }}
{{- end }}

{{/*
Cluster-wide rules of a collector. Args: config (final), collector, root.
*/}}
{{- define "opentelemetry-kube-stack.collector.clusterRules" -}}
{{- $config := .config }}
{{- $access := dict }}
{{- $rules := list }}
{{- $read := "get,list,watch" }}
{{- $allow := "opentelemetry-kube-stack.rbac.allow" }}
{{- /* The kubelet has its own permission for `/pods` since Kubernetes 1.33. Before
that it is part of `nodes/proxy`, which also allows running commands in pods. */}}
{{- $kubeletPods := ternary "/nodes/pods" "/nodes/proxy" (semverCompare ">=1.33-0" (include "opentelemetry-kube-stack.kubeVersion" .root)) }}
{{- $kubeSystem := false }}
{{- $metricsEndpoints := false }}
{{- $receivers := list }}
{{- $processors := list }}
{{- range $_, $pipeline := dig "service" "pipelines" dict $config }}
{{- $receivers = concat $receivers (($pipeline | default dict).receivers | default list) }}
{{- $processors = concat $processors (($pipeline | default dict).processors | default list) }}
{{- end }}

{{- range $name := $receivers | uniq | sortAlpha }}
{{- $type := splitList "/" $name | first }}
{{- $receiver := dig "receivers" $name dict $config | default dict }}
{{- if has $type (list "kubelet_stats" "kubeletstats") }}
{{- include $allow (dict "access" $access "verbs" "get" "resources" (list "/nodes/stats")) }}
{{- $needsPods := not (empty $receiver.extra_metadata_labels) }}
{{- range $metric, $settings := $receiver.metrics }}
{{- if and (regexMatch "_(limit|request)_utilization$" $metric) ($settings | default dict).enabled }}{{- $needsPods = true }}{{- end }}
{{- end }}
{{- if $needsPods }}{{- include $allow (dict "access" $access "verbs" "get" "resources" (list $kubeletPods)) }}{{- end }}
{{- if $receiver.k8s_api_config }}{{- include $allow (dict "access" $access "verbs" "get" "resources" (list "/persistentvolumeclaims" "/persistentvolumes")) }}{{- end }}
{{- else if eq $type "k8s_cluster" }}
{{- include $allow (dict "access" $access "verbs" $read "resources" (list "/namespaces" "/nodes" "/persistentvolumeclaims" "/persistentvolumes" "/pods" "/replicationcontrollers" "/resourcequotas" "/services" "apps/daemonsets" "apps/deployments" "apps/replicasets" "apps/statefulsets" "autoscaling/horizontalpodautoscalers" "batch/cronjobs" "batch/jobs" "discovery.k8s.io/endpointslices")) }}
{{- else if eq $type "k8s_events" }}
{{- include $allow (dict "access" $access "verbs" $read "resources" (list "/events")) }}
{{- else if has $type (list "k8s_objects" "k8sobjects") }}
{{- range $object := $receiver.objects }}
{{- $verbs := ternary "list,watch" "list" (eq ($object.mode | default "pull") "watch") }}
{{- $groups := list ($object.group | default "") }}
{{- if not $object.group }}
{{- /* Without a group the receiver looks the name up in the API. */}}
{{- if eq $object.name "events" }}{{- $groups = list "" "events.k8s.io" }}
{{- else if has $object.name (list "daemonsets" "deployments" "replicasets" "statefulsets") }}{{- $groups = list "apps" }}
{{- else if has $object.name (list "cronjobs" "jobs") }}{{- $groups = list "batch" }}
{{- else if has $object.name (list "ingresses" "networkpolicies") }}{{- $groups = list "networking.k8s.io" }}
{{- end }}
{{- end }}
{{- range $groups }}{{- include $allow (dict "access" $access "verbs" $verbs "resources" (list (printf "%s/%s" . $object.name))) }}{{- end }}
{{- if $object.exclude_namespaces }}{{- include $allow (dict "access" $access "verbs" "list" "resources" (list "/namespaces")) }}{{- end }}
{{- end }}
{{- else if eq $type "prometheus" }}
{{- range $job := dig "config" "scrape_configs" list $receiver }}
{{- range $sd := $job.kubernetes_sd_configs }}
{{- include $allow (dict "access" $access "verbs" $read "resources" (include "opentelemetry-kube-stack.rbac.serviceDiscovery" $sd | fromYamlArray)) }}
{{- end }}
{{- /* A job that sends the service account token scrapes the kubelet or a control
plane component. Which one is only known for the presets. */}}
{{- if contains "/serviceaccount/token" ($job.bearer_token_file | default (dig "authorization" "credentials_file" "" $job)) }}
{{- include $allow (dict "access" $access "verbs" "get" "resources" (list "/nodes/metrics")) }}
{{- if not (has $name (list "prometheus/cadvisor" "prometheus/kubelet")) }}{{- $metricsEndpoints = true }}{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- $monitors := dig "targetAllocator" "prometheusCR" dict .collector | default dict }}
{{- if and (dig "targetAllocator" "enabled" false .collector) $monitors.enabled (not $monitors.denyFSAccessThroughSMs) }}
{{- /* Monitors may use the service account token, like those of this chart do. */}}
{{- include $allow (dict "access" $access "verbs" "get" "resources" (list "/nodes/metrics")) }}
{{- $metricsEndpoints = true }}
{{- end }}

{{- range $name := $processors | uniq | sortAlpha }}
{{- $type := splitList "/" $name | first }}
{{- $processor := dig "processors" $name dict $config | default dict }}
{{- if and (has $type (list "k8s_attributes" "k8sattributes")) (not $processor.passthrough) }}
{{- $resources := list "/pods" }}
{{- $metadata := dig "extract" "metadata" list $processor | default list }}
{{- $from := dict }}
{{- range concat (dig "extract" "labels" list $processor | default list) (dig "extract" "annotations" list $processor | default list) }}
{{- $_ := set $from (.from | default "pod") true }}
{{- end }}
{{- if $from.namespace }}{{- $resources = append $resources "/namespaces" }}{{- end }}
{{- if or $from.node (has "k8s.node.uid" $metadata) }}{{- $resources = append $resources "/nodes" }}{{- end }}
{{- if or $from.deployment $from.replicaset (has "k8s.deployment.uid" $metadata) }}{{- $resources = append $resources "apps/replicasets" }}{{- end }}
{{- if $from.deployment }}{{- $resources = append $resources "apps/deployments" }}{{- end }}
{{- if $from.statefulset }}{{- $resources = append $resources "apps/statefulsets" }}{{- end }}
{{- if $from.daemonset }}{{- $resources = append $resources "apps/daemonsets" }}{{- end }}
{{- if or $from.job $from.cronjob (has "k8s.cronjob.uid" $metadata) }}{{- $resources = append $resources "batch/jobs" }}{{- end }}
{{- if $from.cronjob }}{{- $resources = append $resources "batch/cronjobs" }}{{- end }}
{{- if $from.horizontalpodautoscaler }}{{- $resources = append $resources "autoscaling/horizontalpodautoscalers" }}{{- end }}
{{- include $allow (dict "access" $access "verbs" $read "resources" $resources) }}
{{- if has "k8s.cluster.uid" $metadata }}{{- $kubeSystem = true }}{{- end }}
{{- else if has $type (list "resource_detection" "resourcedetection") }}
{{- $detectors := $processor.detectors | default list }}
{{- if or (has "k8s_api" $detectors) (has "k8snode" $detectors) }}
{{- include $allow (dict "access" $access "verbs" "get" "resources" (list "/nodes")) }}
{{- $kubeSystem = true }}
{{- end }}
{{- if has "openshift" $detectors }}{{- include $allow (dict "access" $access "verbs" $read "resources" (list "config.openshift.io/infrastructures" "config.openshift.io/infrastructures/status")) }}{{- end }}
{{- end }}
{{- end }}

{{- range $name := dig "service" "extensions" list $config }}
{{- if eq (splitList "/" $name | first) "k8s_observer" }}
{{- $observer := dig "extensions" $name dict $config | default dict }}
{{- $resources := list }}
{{- if dig "observe_pods" true $observer }}{{- $resources = append $resources "/pods" }}{{- end }}
{{- if $observer.observe_nodes }}{{- $resources = append $resources "/nodes" }}{{- end }}
{{- if $observer.observe_services }}{{- $resources = append $resources "/services" }}{{- end }}
{{- if $observer.observe_ingresses }}{{- $resources = append $resources "networking.k8s.io/ingresses" }}{{- end }}
{{- include $allow (dict "access" $access "verbs" $read "resources" $resources) }}
{{- end }}
{{- end }}

{{- $rules = include "opentelemetry-kube-stack.rbac.rules" $access | fromYamlArray }}
{{- if $kubeSystem }}
{{- /* The UID of this namespace identifies the cluster. */}}
{{- $rules = append $rules (dict "apiGroups" (list "") "resources" (list "namespaces") "resourceNames" (list "kube-system") "verbs" (list "get" "list" "watch")) }}
{{- end }}
{{- if $metricsEndpoints }}
{{- $rules = append $rules (dict "nonResourceURLs" (list "/metrics" "/metrics/cadvisor") "verbs" (list "get")) }}
{{- end }}
{{- $rules | toYaml }}
{{- end }}

{{/*
Cluster-wide rules of a target allocator. It discovers the targets of monitors and of
the `prometheus` receiver; the collectors scrape them. No Secrets: the allocator hands
their content out only over mTLS, which this chart does not set up.
Args: config (final), collector.
*/}}
{{- define "opentelemetry-kube-stack.targetAllocator.clusterRules" -}}
{{- $access := dict }}
{{- $resources := list "/pods" }}
{{- range $job := dig "receivers" "prometheus" "config" "scrape_configs" list .config }}
{{- range $sd := $job.kubernetes_sd_configs }}
{{- $resources = concat $resources (include "opentelemetry-kube-stack.rbac.serviceDiscovery" $sd | fromYamlArray) }}
{{- end }}
{{- end }}
{{- $monitors := dig "targetAllocator" "prometheusCR" dict .collector | default dict }}
{{- if $monitors.enabled }}
{{- $resources = concat $resources (list "/endpoints" "/namespaces" "/nodes" "/services" "discovery.k8s.io/endpointslices" "monitoring.coreos.com/podmonitors" "monitoring.coreos.com/probes" "monitoring.coreos.com/scrapeconfigs" "monitoring.coreos.com/servicemonitors") }}
{{- if or (hasKey $monitors "probeSelector") (hasKey $monitors "scrapeConfigSelector") }}
{{- $resources = append $resources "networking.k8s.io/ingresses" }}
{{- end }}
{{- end }}
{{- include "opentelemetry-kube-stack.rbac.allow" (dict "access" $access "verbs" "get,list,watch" "resources" $resources) }}
{{- include "opentelemetry-kube-stack.rbac.rules" $access }}
{{- end }}
