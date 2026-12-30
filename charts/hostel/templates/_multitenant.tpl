{{/*
Multi-tenant additions to the upstream opentelemetry-kube-stack chart.
Keep fork logic in this file so upstream merges only touch the call sites.
*/}}

{{/*
Returns an RE2 regex matching tenant namespace names, or "" when no selector is set.
Prefixes are quoted and anchored at the start; regexes must match the whole name.
*/}}
{{- define "opentelemetry-kube-stack.tenantNamespaceRegex" -}}
{{- $selector := .tenantNamespaceSelector | default dict }}
{{- $pattern := $selector.pattern | default "" }}
{{- $matchType := $selector.matchType | default "prefix" }}
{{- if $pattern }}
{{- if contains "{{" $pattern }}
{{- fail "tenantNamespaceSelector.pattern must not contain '{{'" }}
{{- end }}
{{- if eq $matchType "prefix" }}
{{- printf "^%s" (regexQuoteMeta $pattern) }}
{{- else if eq $matchType "regex" }}
{{- $_ := mustRegexMatch $pattern "" }}
{{- /* RE2 accepts a repeated name, but ExtractPatterns then returns empty values. */}}
{{- $names := list }}
{{- range $group := regexFindAll `\(\?P?<\w+>` $pattern -1 }}
{{- $name := regexReplaceAll `^\(\?P?<(.*)>$` $group "${1}" }}
{{- if has $name $names }}
{{- fail (printf "tenantNamespaceSelector.pattern: the group name '%s' is used more than once; put the alternatives into one group, e.g. (?P<%s>a|b)" $name $name) }}
{{- end }}
{{- $names = append $names $name }}
{{- end }}
{{- printf "^(?:%s)$" $pattern }}
{{- else }}
{{- fail (printf "tenantNamespaceSelector.matchType must be 'prefix' or 'regex', got '%s'" $matchType) }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Returns `tenantNamespaceSelector.labels`, a map of variable names to namespace label keys,
as YAML after checking it. Args: root values.
*/}}
{{- define "opentelemetry-kube-stack.tenantLabels" -}}
{{- $selector := .tenantNamespaceSelector | default dict }}
{{- $labels := $selector.labels | default dict }}
{{- $variables := keys (include "opentelemetry-kube-stack.patternVariables" $selector | fromYaml) }}
{{- $result := dict }}
{{- range $name, $key := $labels }}
{{- if $key }}
{{- if or (eq $name "namespace") (not (regexMatch `^[A-Za-z_][A-Za-z0-9_]*$` $name)) }}
{{- fail (printf "tenantNamespaceSelector.labels: '%s' is not a possible variable name; use letters, digits and _, but not 'namespace'" $name) }}
{{- end }}
{{- if not (regexMatch `^([a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?/)?[A-Za-z0-9]([A-Za-z0-9_.-]{0,61}[A-Za-z0-9])?$` (toString $key)) }}
{{- fail (printf "tenantNamespaceSelector.labels.%s: '%s' is not a valid label key" $name $key) }}
{{- end }}
{{- $_ := set $result $name $key }}
{{- end }}
{{- end }}
{{- if $result.tenant }}
{{- range $name := without $variables "namespace" "tenant" | sortAlpha }}
{{- if not (get $result $name) }}
{{- fail (printf "tenantNamespaceSelector.labels.%s is missing: a namespace found by its tenant label also needs a value for {%s}, which only its name would give" $name $name) }}
{{- end }}
{{- end }}
{{- else if and $result (not $selector.pattern) }}
{{- fail "tenantNamespaceSelector.labels.tenant is required without tenantNamespaceSelector.pattern; no namespace would belong to a tenant" }}
{{- end }}
{{- $result | toYaml }}
{{- end }}

{{/*
Returns "true" if namespaces can belong to a tenant, by name or by label. Args: root values.
*/}}
{{- define "opentelemetry-kube-stack.selectsTenants" -}}
{{- if or (include "opentelemetry-kube-stack.tenantNamespaceRegex" .) (include "opentelemetry-kube-stack.tenantLabels" . | fromYaml).tenant }}true{{ end }}
{{- end }}

{{/*
OTTL condition for a tenant namespace: its name matches, or it has the tenant label.
Args: name (OTTL path of the name), label (OTTL path of the label's value, or ""), regex.
*/}}
{{- define "opentelemetry-kube-stack.isTenant" -}}
{{- $conditions := list }}
{{- if .regex }}
{{- $conditions = append $conditions (printf "IsMatch(%s, \"%s\")" .name (include "opentelemetry-kube-stack.ottlString" .regex)) }}
{{- end }}
{{- if .label }}
{{- $conditions = append $conditions (printf "%s != nil" .label) }}
{{- end }}
{{- if eq (len $conditions) 1 }}{{ first $conditions }}{{ else }}({{ join " or " $conditions }}){{ end }}
{{- end }}

{{/*
Returns an RE2 regex matching names that look like a tenant namespace
(`tenantNamespaceSelector.nearMiss.pattern`), or "" when it is not set. It may match
tenant namespaces, too: `applyNearMiss` only sees what is left after they are removed.
*/}}
{{- define "opentelemetry-kube-stack.nearMissRegex" -}}
{{- $pattern := dig "nearMiss" "pattern" "" (.tenantNamespaceSelector | default dict) | default "" }}
{{- if $pattern }}
{{- if contains "{{" $pattern }}
{{- fail "tenantNamespaceSelector.nearMiss.pattern must not contain '{{'" }}
{{- end }}
{{- $regex := printf "^(?:%s)$" $pattern }}
{{- if mustRegexMatch $regex "" }}
{{- fail "tenantNamespaceSelector.nearMiss.pattern must not match an empty name, because data of nodes has no namespace" }}
{{- end }}
{{- if not (include "opentelemetry-kube-stack.selectsTenants" .) }}
{{- fail "tenantNamespaceSelector.nearMiss.pattern requires tenantNamespaceSelector.pattern or labels.tenant" }}
{{- end }}
{{- $regex }}
{{- end }}
{{- end }}

{{/*
Escapes a regex for use inside a double-quoted OTTL string literal.
*/}}
{{- define "opentelemetry-kube-stack.ottlString" -}}
{{- . | replace "\\" "\\\\" | replace "\"" "\\\"" }}
{{- end }}

{{/*
Adds platform or tenant destination exporter entries to the collector config as
`<type>/<kind>-<name>` and returns their names as a YAML list. Args: config,
collector, exporters, kind, valuesKey, extra (config merged into every exporter except
`kafka` and those that set `tenantHeaders: false`).
*/}}
{{- define "opentelemetry-kube-stack.collector.addExporters" -}}
{{- $names := list }}
{{- $all := .config.exporters | default dict }}
{{- $queueMiB := include "opentelemetry-kube-stack.collector.diskQueueMiB" .collector | int64 }}
{{- range $i, $exporter := .exporters }}
{{- $name := required (printf "%s[%d].name is required" $.valuesKey $i) $exporter.name }}
{{- $type := required (printf "%s[%d].type is required" $.valuesKey $i) $exporter.type }}
{{- $exporterName := printf "%s/%s-%s" $type $.kind $name }}
{{- if has $exporterName $names }}
{{- fail (printf "%s: duplicate exporter '%s'" $.valuesKey $exporterName) }}
{{- end }}
{{- $exporterConfig := deepCopy ($exporter.config | default dict) }}
{{- if $exporter.endpoint }}
{{- $_ := set $exporterConfig "endpoint" $exporter.endpoint }}
{{- end }}
{{- if and (ne $type "kafka") (ne (toString (dig "tenantHeaders" true $exporter)) "false") }}
{{- $exporterConfig = mustMergeOverwrite $exporterConfig (deepCopy ($.extra | default dict)) }}
{{- end }}
{{- if and $queueMiB (regexMatch "^(otlp(_?http|_grpc)?|kafka)$" $type) }}
{{- $exporterConfig = include "opentelemetry-kube-stack.collector.diskQueueExporter" (dict "exporter" $exporterConfig "sizeMiB" $queueMiB) | fromYaml }}
{{- end }}
{{- if and (hasSuffix "-metrics" $.kind) (regexMatch "^otlp(_?http|_grpc)?$" $type) (ne (toString (dig "sending_queue" "enabled" true $exporterConfig)) "false") }}
{{- /* One request at a time keeps the order of samples, which Mimir and Prometheus
reject out of order by default. The queues of a destination still send in parallel. */}}
{{- $_ := set $exporterConfig "sending_queue" (mustMergeOverwrite (dict "num_consumers" 1) ($exporterConfig.sending_queue | default dict)) }}
{{- end }}
{{- $_ := set $all $exporterName $exporterConfig }}
{{- $names = append $names $exporterName }}
{{- end }}
{{- $_ := set .config "exporters" $all }}
{{- $names | toYaml }}
{{- end }}

{{/*
Size of the on-disk exporter queues of a collector in MiB, 0 or "" for queues in memory.
They are in the host directory that `storeCheckpoints` mounts, or else in a temporary
volume of the pod, which needs no root (`temporaryDiskQueue`).
*/}}
{{- define "opentelemetry-kube-stack.collector.diskQueueMiB" -}}
{{- $logs := dig "presets" "logsCollection" dict . }}
{{- if and $logs.enabled $logs.storeCheckpoints }}
{{- $logs.diskQueueMiB | default 0 }}
{{- else }}
{{- include "opentelemetry-kube-stack.collector.temporaryDiskQueueMiB" . }}
{{- end }}
{{- end }}

{{/*
Size of the exporter queues in a temporary volume in MiB, 0 or "" if there is no such
volume. Collectors with a host directory use that one instead.
*/}}
{{- define "opentelemetry-kube-stack.collector.temporaryDiskQueueMiB" -}}
{{- $presets := .presets | default dict }}
{{- if not (and (dig "logsCollection" "enabled" false $presets) (dig "logsCollection" "storeCheckpoints" false $presets)) }}
{{- dig "temporaryDiskQueue" "sizeMiB" 0 $presets }}
{{- end }}
{{- end }}

{{/*
Puts the sending queue of an OTLP or Kafka exporter on disk. Settings of the exporter win; its
`queue_size` keeps its own unit. Args: exporter (config), sizeMiB.
*/}}
{{- define "opentelemetry-kube-stack.collector.diskQueueExporter" -}}
{{- $exporter := .exporter }}
{{- $queue := $exporter.sending_queue | default dict }}
{{- $inMemory := or (eq (toString $queue.enabled) "false") $queue.wait_for_result (hasKey $queue "storage") }}
{{- if not $inMemory }}
{{- $_ := set $queue "storage" "file_storage/queue" }}
{{- if not (or $queue.queue_size $queue.sizer) }}
{{- $_ := set $queue "sizer" "bytes" }}
{{- $_ := set $queue "queue_size" (mul .sizeMiB 1048576) }}
{{- /* Without its own sizer, the batch would now be measured in bytes, too. */}}
{{- if and (kindIs "map" $queue.batch) (not (dig "batch" "sizer" "" $queue)) }}
{{- $_ := set $queue.batch "sizer" "items" }}
{{- end }}
{{- end }}
{{- $_ := set $exporter "sending_queue" $queue }}
{{- /* The default gives up after 5 minutes. No limit would let requests that the
backend never accepts block the queue forever. */}}
{{- $_ := set $exporter "retry_on_failure" (mustMergeOverwrite (dict "max_elapsed_time" "1h") ($exporter.retry_on_failure | default dict)) }}
{{- end }}
{{- $exporter | toYaml }}
{{- end }}

{{/*
Whether a tenant exporter is split over several queues: OTLP exporters with a sending
queue. Copies of other types may not be safe, e.g. of `file` with one path, or cost too
much: every `kafka` exporter opens its own connections to all brokers.
Returns "true" or "". Args: type, exporter (config).
*/}}
{{- define "opentelemetry-kube-stack.splitsTenantQueue" -}}
{{- if and (regexMatch "^otlp(_?http|_grpc)?$" .type) (ne (toString (dig "sending_queue" "enabled" true .exporter)) "false") }}true{{ end }}
{{- end }}

{{/*
Divides the `queue_size` of an exporter by 4, so that it stays the total of all its
queues. A queue must hold at least one batch, or the collector does not start.
*/}}
{{- define "opentelemetry-kube-stack.quarterOfQueue" -}}
{{- $exporter := . }}
{{- $queue := $exporter.sending_queue | default dict }}
{{- if or (kindIs "float64" $queue.queue_size) (kindIs "int64" $queue.queue_size) (kindIs "int" $queue.queue_size) }}
{{- $size := max 1 (div (int64 $queue.queue_size) 4) }}
{{- $sizer := $queue.sizer | default "requests" }}
{{- $batch := $queue.batch }}
{{- if and (kindIs "map" $batch) (eq $sizer (dig "sizer" (ternary $sizer "items" (hasKey $queue "sizer")) $batch)) }}
{{- $size = max $size (min (int64 $queue.queue_size) (dig "min_size" 8192 $batch | int64)) }}
{{- end }}
{{- $_ := set $queue "queue_size" $size }}
{{- end }}
{{- $exporter | toYaml }}
{{- end }}

{{/*
OTTL settings per signal for the platform and tenant paths.
*/}}
{{- define "opentelemetry-kube-stack.multiTenantSignal" -}}
{{- if eq . "metrics" }}
context: datapoint
statements: metric_statements
conditions: metric_conditions
{{- else if eq . "logs" }}
context: log
statements: log_statements
conditions: log_conditions
{{- else }}
{{- fail (printf "unsupported signal '%s'" .) }}
{{- end }}
{{- end }}

{{/*
Returns the processor list with `insert` placed right after the last `k8s_attributes`,
which sets the namespace, or else after `memory_limiter`. Processors from the values run
later, so they cannot change which tenant data belongs to. Args: processors, insert.
*/}}
{{- define "opentelemetry-kube-stack.insertAfterIdentity" -}}
{{- $position := 0 }}
{{- range $i, $processor := .processors }}
{{- if regexMatch "^(memory_limiter|k8s_?attributes)(/|$)" $processor }}
{{- $position = add1 $i | int }}
{{- end }}
{{- end }}
{{- concat (slice .processors 0 $position) .insert (slice .processors $position) | toYaml }}
{{- end }}

{{/*
Returns the `processors` of a destination for one signal as a YAML list. They run after
the tenant is known and its requests are split. A processor that holds data back sends it
on without the request metadata, i.e. without headers, topic and queue of the tenant, so
only types that pass each request straight on are allowed.
Args: processors (per signal), signal, config, valuesKey.
*/}}
{{- define "opentelemetry-kube-stack.destinationSteps" -}}
{{- $steps := get (.processors | default dict) .signal | default list }}
{{- $allowed := list "attributes" "filter" "groupbyattrs" "metrics_transform" "probabilistic_sampler" "redaction" "resource" "transform" "unroll" }}
{{- range $step := $steps }}
{{- if not (has (splitList "/" $step | first) $allowed) }}
{{- fail (printf "%s.processors.%s: '%s' is not supported, because it could hold data back and lose its tenant; use one of these types: %s" $.valuesKey $.signal $step (join ", " $allowed)) }}
{{- end }}
{{- if not (hasKey ($.config.processors | default dict) $step) }}
{{- fail (printf "%s.processors.%s: '%s' is not defined; define it in defaultCRConfig.config.processors, so that all collectors have it" $.valuesKey $.signal $step) }}
{{- end }}
{{- end }}
{{- $steps | toYaml }}
{{- end }}

{{/*
Fails for values of 0.2.0 that would otherwise be ignored. Empty lists and
`action: warn` are the old defaults, which `helm upgrade --reuse-values` keeps.
Args: root values.
*/}}
{{- define "opentelemetry-kube-stack.removedValues" -}}
{{- $old := .platformExporters | default dict }}
{{- if or (not (kindIs "map" $old)) $old.metrics $old.logs }}
{{- fail "platformExporters was renamed: move its content to platformDestination.exporters (see UPGRADING.md)" }}
{{- end }}
{{- if eq (dig "nearMiss" "action" "" (.tenantNamespaceSelector | default dict) | toString) "drop" }}
{{- fail "tenantNamespaceSelector.nearMiss.action was removed: to drop the data, add a filter to platformDestination.processors (see UPGRADING.md)" }}
{{- end }}
{{- end }}

{{/*
Fails if a destination has processors for a signal that it does not export.
Args: destination, valuesKey.
*/}}
{{- define "opentelemetry-kube-stack.unusedSteps" -}}
{{- range $signal, $steps := .destination.processors }}
{{- if and $steps (not (get ($.destination.exporters | default dict) $signal)) }}
{{- fail (printf "%s.processors.%s has no effect without %s.exporters.%s" $.valuesKey $signal $.valuesKey $signal) }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Fails if a pipeline from the values exports data of a receiver that the routing uses.
Such a pipeline would send data of all tenants to one place. `debug` exporters only
write to the collector's log. Args: collector, own (pipeline names from the values).
*/}}
{{- define "opentelemetry-kube-stack.collector.rejectBypass" -}}
{{- $pipelines := dig "service" "pipelines" dict .collector.config }}
{{- range $signal := list "metrics" "logs" }}
{{- $routed := list }}
{{- range $path := list "entry" "platform" "tenant" "scraped" }}
{{- $routed = concat $routed (dig (printf "%s/%s" $signal $path) "receivers" list $pipelines) }}
{{- end }}
{{- if or (hasKey $pipelines (printf "%s/platform" $signal)) (hasKey $pipelines (printf "%s/tenant" $signal)) }}
{{- range $name := $.own }}
{{- $pipeline := get $pipelines $name | default dict }}
{{- $exports := false }}
{{- range $exporter := $pipeline.exporters }}
{{- if not (regexMatch "^debug(/|$)" $exporter) }}
{{- $exports = true }}
{{- end }}
{{- end }}
{{- if and $exports (regexMatch (printf "^%s(/|$)" $signal) $name) }}
{{- range $receiver := $pipeline.receivers }}
{{- if has $receiver $routed }}
{{- fail (printf "collector %q: the pipeline '%s' would export data of all tenants from the receiver '%s' without routing; use the processors and exporters of a destination, or give the pipeline a receiver of its own" ($.collector.suffix | default "unnamed") $name $receiver) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/*
OTTL condition for pushed data: only pushed data has a client address, so it does
not hold for scraped metrics, events and log files.
*/}}
{{- define "opentelemetry-kube-stack.pushedCondition" -}}
otelcol.client.addr != nil and otelcol.client.addr != ""
{{- end }}

{{/*
Returns "true" if one of the receivers (a list) can be sent data, and "" if all of them
only collect.
*/}}
{{- define "opentelemetry-kube-stack.receivesPushedData" -}}
{{- $push := "" }}
{{- range $receiver := . }}
{{- if not (regexMatch "^(file_?log|journald|prometheus|k8s_?objects|k8s_?events|k8s_?cluster|kubelet_?stats|host_?metrics)(/|$)|^forward/scraped$" $receiver) }}
{{- $push = "true" }}
{{- end }}
{{- end }}
{{- $push }}
{{- end }}

{{/*
Makes the connection the only source of the namespace of pushed data. Senders are
free to set any resource attribute, `k8s_attributes` looks pods up by those
attributes and never overwrites them, and a pod annotation can replace the
namespace it extracts. So these processors run before all others:
1. `transform/pushed-claims-*` removes every attribute that identifies a pod.
2. `<k8s_attributes>/connection` sets the namespace from the client address only.
3. `filter/tenant-unattributed-*` drops and counts what has no namespace now, because
   its sender is not a known pod: the first pushes of a new pod, host-network pods, and
   senders outside the cluster. It runs before `resource_detection`, which adds the
   collector's own namespace if the values override its `env` settings.
Only with `trustedSenders` (user names):
- `transform/pushed-namespace-*` runs before step 3. It accepts a claimed namespace if
  there is no known pod, the receiver has authenticated one of the users, and its name is
  not that of a tenant. Tenants found by label are recognized later, by
  `applyTenantDecision`. The client address would not do: with many network plugins, a
  host-network pod has an address of the pod network, like a new tenant pod.
- `transform/pushed-node-*` runs after the last `resource_detection`, which adds the
  collector's own node. Without a known pod, the sender can be on any node or on none,
  so only the `host.*` and `k8s.node.*` attributes it sent itself stay. The steps before
  keep them as `mt.sender.*` until then.
Not needed if all receivers only collect. Returns the new processor list. Args:
collector, receivers, processors, signal, tenantNamespaceRegex, trustedSenders.
*/}}
{{- define "opentelemetry-kube-stack.collector.addPushedIdentity" -}}
{{- $config := .collector.config }}
{{- if not (include "opentelemetry-kube-stack.receivesPushedData" .receivers) }}
{{- .processors | toYaml }}
{{- else }}
{{- $s := include "opentelemetry-kube-stack.multiTenantSignal" .signal | fromYaml }}
{{- $pushed := include "opentelemetry-kube-stack.pushedCondition" . }}
{{- $main := dict }}
{{- $keys := list "k8s.namespace.name" "k8s.node.name" "k8s.pod.ip" "k8s.pod.name" "k8s.pod.uid" }}
{{- range $processor := .processors }}
{{- if regexMatch "^k8s_?attributes(/|$)" $processor }}
{{- $main = get $config.processors $processor | default dict }}
{{- range $association := $main.pod_association }}
{{- range $source := $association.sources }}
{{- if eq $source.from "resource_attribute" }}
{{- $keys = append $keys $source.name }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- $quoted := list }}
{{- range $key := $keys | uniq | sortAlpha }}
{{- $quoted = append $quoted (regexQuoteMeta $key) }}
{{- end }}
{{- $claims := printf "transform/pushed-claims-%s" .signal }}
{{- $connection := printf "%s/connection" (get .collector._componentNames "k8sattributes") }}
{{- $namespace := printf "transform/pushed-namespace-%s" .signal }}
{{- $filter := printf "filter/tenant-unattributed-%s" .signal }}
{{- $node := printf "transform/pushed-node-%s" .signal }}
{{- $lastDetection := -1 }}
{{- range $i, $processor := .processors }}
{{- if regexMatch "^resource_?detection(/|$)" $processor }}
{{- $lastDetection = $i }}
{{- end }}
{{- end }}
{{- /* delete_matching_keys, because delete_key leaves the second of two equal keys. */}}
{{- $claimsStatements := list
  (printf "delete_matching_keys(resource.attributes, \"^(?:%s)$\")" (include "opentelemetry-kube-stack.ottlString" (join "|" $quoted)))
}}
{{- if .trustedSenders }}
{{- $claimsStatements = concat (list
  "delete_matching_keys(resource.attributes, \"^mt\\\\.\")"
  "set(resource.attributes[\"mt.claimed\"], resource.attributes[\"k8s.namespace.name\"])"
  "set(resource.attributes[\"mt.sender.k8s.node.name\"], resource.attributes[\"k8s.node.name\"]) where resource.attributes[\"k8s.node.name\"] != nil"
) $claimsStatements }}
{{- end }}
{{- $notTenant := "" }}
{{- if .tenantNamespaceRegex }}
{{- $notTenant = printf " and not IsMatch(resource.attributes[\"mt.claimed\"], \"%s\")" (include "opentelemetry-kube-stack.ottlString" .tenantNamespaceRegex) }}
{{- end }}
{{- $users := list }}
{{- range $user := .trustedSenders }}
{{- $users = append $users (printf "otelcol.client.auth.attributes[\"username\"] == %s" ($user | toJson)) }}
{{- end }}
{{- $trusted := printf "(%s)" (join " or " $users) }}
{{- $acceptClaim := printf "set(resource.attributes[\"k8s.namespace.name\"], resource.attributes[\"mt.claimed\"]) where resource.attributes[\"k8s.namespace.name\"] == nil%s and %s" $notTenant $trusted }}
{{- $namespaceStatements := list
  "set(resource.attributes[\"mt.no_pod\"], true) where resource.attributes[\"k8s.namespace.name\"] == nil"
  "replace_all_patterns(resource.attributes, \"key\", \"^((?:host|k8s\\\\.node)\\\\.)\", \"mt.sender.$$1\") where resource.attributes[\"mt.no_pod\"] == true"
  $acceptClaim
  "delete_key(resource.attributes, \"mt.claimed\")"
  "delete_matching_keys(resource.attributes, \"^mt\\\\.\") where resource.attributes[\"mt.no_pod\"] == nil"
}}
{{- $nodeStatements := list
  "delete_matching_keys(resource.attributes, \"^(?:host|k8s\\\\.node)\\\\.\")"
  "replace_all_patterns(resource.attributes, \"key\", \"^mt\\\\.sender\\\\.\", \"\")"
  "delete_key(resource.attributes, \"mt.no_pod\")"
}}
{{- $connectionConfig := pick $main "auth_type" "context" "filter" }}
{{- if and (not $main) (eq .collector.mode "daemonset") }}
{{- $_ := set $connectionConfig "filter" (dict "node_from_env_var" "OTEL_K8S_NODE_NAME") }}
{{- end }}
{{- /* A short grace period: a deleted pod's address can be reused by another tenant. */}}
{{- $connectionConfig = mustMergeOverwrite (deepCopy $connectionConfig) (dict
  "pod_association" (list (dict "sources" (list (dict "from" "connection"))))
  "pod_delete_grace_period" "10s"
  "extract" (dict "metadata" (list "k8s.namespace.name"))
) }}
{{- /* error_mode propagate: data is rejected rather than passed on with its claims. */}}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) (dict
  $claims (dict "error_mode" "propagate" $s.statements (list (dict "context" "resource" "conditions" (list $pushed) "statements" $claimsStatements)))
  $connection $connectionConfig
  $filter (dict "error_mode" "propagate" $s.conditions (list (dict "conditions" (list (printf "resource.attributes[\"k8s.namespace.name\"] == nil and %s" $pushed)))))
)) }}
{{- if .trustedSenders }}
{{- $_ := set $config "processors" (mustMergeOverwrite $config.processors (dict
  $namespace (dict "error_mode" "propagate" $s.statements (list (dict "context" "resource" "conditions" (list $pushed) "statements" $namespaceStatements)))
  $node (dict "error_mode" "propagate" $s.statements (list (dict "context" "resource" "conditions" (list "resource.attributes[\"mt.no_pod\"] == true") "statements" $nodeStatements)))
)) }}
{{- $split := add1 $lastDetection | int }}
{{- concat (list $claims $connection $namespace $filter) (slice .processors 0 $split) (list $node) (slice .processors $split) | toYaml }}
{{- else }}
{{- concat (list $claims $connection $filter) .processors | toYaml }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Keeps scraped apps from choosing a tenant, for the Prometheus receivers that do not come
from this chart, i.e. own scrape jobs and the target allocator:
- Labels of `target_info` become resource attributes and overwrite the namespace that
  the service discovery found, so `k8s.*` labels are removed from every series. For
  monitors, `protectMonitors` does the same.
- `metrics/scraped` marks their data with `hostel.untrusted`, so that `applyTenantDecision`
  does not use the `namespace` label of a series. The receivers in
  `presets.tenantMetrics.trustedReceivers`, and those of the chart that report on other
  namespaces, such as kube-state-metrics, skip this.
Args: collector (modified).
*/}}
{{- define "opentelemetry-kube-stack.collector.protectScrapedNamespace" -}}
{{- $config := .collector.config }}
{{- $preset := dig "presets" "tenantMetrics" dict .collector }}
{{- $pipeline := dig "service" "pipelines" "metrics" dict $config | default dict }}
{{- if and (or $preset.enabled (dig "presets" "platformMetrics" "enabled" false .collector)) $pipeline.receivers }}
{{- $own := list "prometheus/cadvisor" "prometheus/collectors" "prometheus/kube_state_metrics" "prometheus/kubelet" "prometheus/node_exporter" "prometheus/pod_annotations" }}
{{- $trusted := $preset.trustedReceivers | default list }}
{{- range $name := $trusted }}
{{- if not (has $name $pipeline.receivers) }}
{{- fail (printf "presets.tenantMetrics.trustedReceivers: '%s' is not a receiver of the metrics pipeline; available: %s" $name ($pipeline.receivers | sortAlpha | join ", ")) }}
{{- end }}
{{- end }}
{{- $checked := list }}
{{- $others := list }}
{{- range $name := $pipeline.receivers }}
{{- if and (regexMatch "^prometheus(/|$)" $name) (not (has $name $own)) }}
{{- range $job := dig $name "config" "scrape_configs" list $config.receivers }}
{{- $_ := set $job "metric_relabel_configs" (append ($job.metric_relabel_configs | default list) (dict "action" "labeldrop" "regex" "k8s\\..+")) }}
{{- end }}
{{- if or (has $name $trusted) (not $preset.enabled) }}
{{- $others = append $others $name }}
{{- else }}
{{- $checked = append $checked $name }}
{{- end }}
{{- else }}
{{- $others = append $others $name }}
{{- end }}
{{- end }}
{{- if $checked }}
{{- $mark := "transform/untrusted-metrics" }}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) (dict $mark (dict "error_mode" "propagate" "metric_statements" (list (dict "context" "resource" "statements" (list "set(resource.attributes[\"hostel.untrusted\"], true)")))))) }}
{{- $processors := list }}
{{- range $processor := $pipeline.processors }}
{{- if regexMatch "^memory_limiter(/|$)" $processor }}
{{- $processors = append $processors $processor }}
{{- end }}
{{- end }}
{{- $_ := set $config "connectors" (mustMergeOverwrite ($config.connectors | default dict) (dict "forward/scraped" dict)) }}
{{- $_ := set $config.service.pipelines "metrics/scraped" (dict "receivers" $checked "processors" (append $processors $mark) "exporters" (list "forward/scraped")) }}
{{- $_ := set $pipeline "receivers" (append $others "forward/scraped") }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Settings for the `env` detector of `resource_detection`. OTEL_RESOURCE_ATTRIBUTES holds
the collector's own pod, which must not be added to data of other pods or of no pod.
*/}}
{{- define "opentelemetry-kube-stack.collector.ownPodFilter" -}}
env:
  attributes:
    excluded: [k8s.namespace.name, k8s.pod.ip, k8s.pod.name]
{{- end }}

{{/*
Adds `transform/objects-node` after `resource_detection` in every logs pipeline that gets
data of a `k8s_objects` receiver, directly or through `logs/entry`. One collector reads the events and objects of the whole cluster,
so its own node, which `resource_detection` adds, says nothing about them.
Args: config (modified).
*/}}
{{- define "opentelemetry-kube-stack.collector.removeNodeFromObjects" -}}
{{- $name := "transform/objects-node" }}
{{- $entry := dig "service" "pipelines" "logs/entry" "receivers" list .config }}
{{- range $key, $pipeline := (dig "service" "pipelines" dict .config) }}
{{- $receivers := ($pipeline | default dict).receivers | default list }}
{{- if has "routing/logs" $receivers }}
{{- $receivers = concat $receivers $entry }}
{{- end }}
{{- if and (regexMatch "^logs(/|$)" $key) (regexMatch "(^| )k8s_?objects(/| |$)" (join " " $receivers)) }}
{{- $processors := list }}
{{- range $processor := $pipeline.processors }}
{{- $processors = append $processors $processor }}
{{- if regexMatch "^resource_?detection(/|$)" $processor }}
{{- $processors = append $processors $name }}
{{- $_ := set $.config.processors $name (dict "error_mode" "ignore" "log_statements" (list (dict
  "context" "scope"
  "conditions" (list "scope.name == \"github.com/open-telemetry/opentelemetry-collector-contrib/receiver/k8sobjectsreceiver\"")
  "statements" (list "delete_matching_keys(resource.attributes, \"^(?:host|k8s\\\\.node)\\\\.\")")
))) }}
{{- end }}
{{- end }}
{{- $_ := set $pipeline "processors" ($processors | uniq) }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Applies the platform and tenant paths for metrics and logs, as enabled by the
collector presets `platformMetrics`, `tenantMetrics`, `platformLogs` and
`tenantLogs`. Then, for every collector:
- adds the storage of the on-disk exporter queues, if an exporter uses it;
- removes the `metrics` and `logs` pipelines these paths were copied from if they
  only export to `debug`, because they would process every item once more;
- moves `memory_limiter` to the front, before the processors that presets put
  first, so that data is refused before any work is done on it.
Args: collector, values (root values).
*/}}
{{- define "opentelemetry-kube-stack.collector.applyMultiTenantConfig" -}}
{{- $collector := .collector }}
{{- $values := .values }}
{{- $signals := list "metrics" "logs" }}
{{- $regex := include "opentelemetry-kube-stack.tenantNamespaceRegex" $values }}
{{- $nearMissRegex := include "opentelemetry-kube-stack.nearMissRegex" $values }}
{{- $labels := include "opentelemetry-kube-stack.tenantLabels" $values | fromYaml }}
{{- $ownPipelines := keys (dig "service" "pipelines" dict $collector.config) | sortAlpha }}
{{- if include "opentelemetry-kube-stack.selectsTenants" $values }}
{{- include "opentelemetry-kube-stack.collector.protectScrapedNamespace" (dict "collector" $collector) }}
{{- end }}
{{- $platform := $values.platformDestination | default dict }}
{{- $platformExporters := $platform.exporters | default dict }}
{{- if not (kindIs "map" $platformExporters) }}
{{- fail "platformDestination.exporters must map signals to exporter lists, e.g. {metrics: [...], logs: [...]}" }}
{{- end }}
{{- range $key := keys $platformExporters }}
{{- if not (has $key $signals) }}
{{- fail (printf "platformDestination.exporters: unknown signal '%s'; use metrics or logs" $key) }}
{{- end }}
{{- end }}
{{- if and $nearMissRegex (not $platformExporters.metrics) (not $platformExporters.logs) }}
{{- fail "tenantNamespaceSelector.nearMiss.pattern requires platformDestination.exporters; without them only data of tenant namespaces is exported" }}
{{- end }}
{{- range $i, $destination := ($values.tenantDestinations | default list) }}
{{- if not (kindIs "map" $destination.exporters) }}
{{- fail (printf "tenantDestinations[%d].exporters must map signals to exporter lists, e.g. {metrics: [...], logs: [...]}" $i) }}
{{- end }}
{{- $count := 0 }}
{{- range $key, $exporters := $destination.exporters }}
{{- if not (has $key $signals) }}
{{- fail (printf "tenantDestinations[%d].exporters: unknown signal '%s'; use metrics or logs" $i $key) }}
{{- end }}
{{- $count = add $count (len ($exporters | default list)) }}
{{- end }}
{{- if not $count }}
{{- fail (printf "tenantDestinations[%d].exporters must contain at least one exporter" $i) }}
{{- end }}
{{- end }}
{{- include "opentelemetry-kube-stack.unusedSteps" (dict "destination" $platform "valuesKey" "platformDestination") }}
{{- range $i, $destination := ($values.tenantDestinations | default list) }}
{{- include "opentelemetry-kube-stack.unusedSteps" (dict "destination" $destination "valuesKey" (printf "tenantDestinations[%d]" $i)) }}
{{- end }}
{{- range $signal := $signals }}
{{- $exporters := get $platformExporters $signal | default list }}
{{- $toPlatform := and (dig "presets" (printf "platform%s" (title $signal)) "enabled" false $collector) (not (empty $exporters)) }}
{{- $hasDestinations := false }}
{{- range $destination := ($values.tenantDestinations | default list) }}
{{- if get $destination.exporters $signal }}
{{- $hasDestinations = true }}
{{- end }}
{{- end }}
{{- $toTenants := and (dig "presets" (printf "tenant%s" (title $signal)) "enabled" false $collector) $hasDestinations }}
{{- if or $toPlatform $toTenants }}
{{- $_ := set $collector "config" (include "opentelemetry-kube-stack.collector.applyTenantDecision" (dict "collector" $collector "signal" $signal "toPlatform" $toPlatform "toTenants" $toTenants "tenantNamespaceSelector" $values.tenantNamespaceSelector "tenantNamespaceRegex" $regex "labels" $labels "trustedSenders" ($toPlatform | ternary $platform.trustedSenders list)) | fromYaml) }}
{{- end }}
{{- if $toPlatform }}
{{- $_ := set $collector "config" (include "opentelemetry-kube-stack.collector.applyPlatformConfig" (dict "collector" $collector "signal" $signal "exporters" $exporters "steps" $platform.processors "nearMissRegex" $nearMissRegex) | fromYaml) }}
{{- end }}
{{- if $toTenants }}
{{- $_ := set $collector "config" (include "opentelemetry-kube-stack.collector.applyTenantConfig" (dict "collector" $collector "signal" $signal "destinations" $values.tenantDestinations "headers" $values.tenantHeaders "metadata" $values.tenantMetadata "splitQueues" $values.splitTenantQueues "tenantNamespaceSelector" $values.tenantNamespaceSelector) | fromYaml) }}
{{- end }}
{{- end }}
{{- $usesDisk := false }}
{{- range $exporter := $collector.config.exporters | default dict }}
{{- if eq (dig "sending_queue" "storage" "" ($exporter | default dict) | toString) "file_storage/queue" }}
{{- $usesDisk = true }}
{{- end }}
{{- end }}
{{- if $usesDisk }}
{{- /* `fsync`: the collector does not start with a file damaged by a node crash. */}}
{{- $storage := dict "directory" "/var/lib/otelcol/queue" "create_directory" true "fsync" true "compaction" (dict "on_rebound" true "cleanup_on_start" true "directory" "/var/lib/otelcol/queue") }}
{{- $_ := set $collector.config "extensions" (mustMergeOverwrite (dict "file_storage/queue" $storage) ($collector.config.extensions | default dict)) }}
{{- $_ := set $collector.config.service "extensions" (append ($collector.config.service.extensions | default list) "file_storage/queue" | uniq) }}
{{- end }}
{{- include "opentelemetry-kube-stack.collector.rejectBypass" (dict "collector" $collector "own" $ownPipelines) }}
{{- $pipelines := dig "service" "pipelines" dict $collector.config }}
{{- range $signal := $signals }}
{{- if or (hasKey $pipelines (printf "%s/platform" $signal)) (hasKey $pipelines (printf "%s/tenant" $signal)) }}
{{- if eq (toJson (get $pipelines $signal).exporters) `["debug"]` }}
{{- $_ := unset $pipelines $signal }}
{{- end }}
{{- end }}
{{- end }}
{{- include "opentelemetry-kube-stack.collector.removeNodeFromObjects" (dict "config" $collector.config) }}
{{- range $pipeline := $pipelines }}
{{- if $pipeline }}
{{- $limiters := list }}
{{- $others := list }}
{{- range $processor := $pipeline.processors }}
{{- if regexMatch "^memory_limiter(/|$)" $processor }}
{{- $limiters = append $limiters $processor }}
{{- else }}
{{- $others = append $others $processor }}
{{- end }}
{{- end }}
{{- if $limiters }}
{{- $_ := set $pipeline "processors" (concat $limiters $others) }}
{{- end }}
{{- end }}
{{- end }}
{{- $collector.config | toYaml }}
{{- end }}

{{/*
Returns GOMEMLIMIT for a collector: 80% of its memory limit in bytes. Without it, the
operator sets 100%, so the garbage collector does not work harder before the kernel
kills the process. Returns "" if there is no limit, its unit is unusual, or
GOMEMLIMIT is set in the values. Args: collector, extraEnvs.
*/}}
{{- define "opentelemetry-kube-stack.collector.goMemLimit" -}}
{{- $limit := dig "resources" "limits" "memory" "" .collector | toString }}
{{- $units := dict "" 1 "k" 1000 "M" 1000000 "G" 1000000000 "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 }}
{{- $names := list }}
{{- range $env := concat (.extraEnvs | default list) (.collector.env | default list) }}
{{- $names = append $names $env.name }}
{{- end }}
{{- if and (not (has "GOMEMLIMIT" $names)) (regexMatch "^[0-9]+(\\.[0-9]+)?(k|M|G|Ki|Mi|Gi)?$" $limit) }}
{{- $number := regexFind "^[0-9.]+" $limit }}
{{- mulf (float64 $number) (get $units (trimPrefix $number $limit)) 0.8 | int64 }}
{{- end }}
{{- end }}

{{/*
Decides once per item whether it belongs to a tenant, and to which. The decision is in the
attributes `hostel.*`; data without `hostel.namespace` belongs to the platform. It is made
right after `k8s_attributes`, before all processors from the values.
- `<signal>/entry` has the receivers of the `<signal>` pipeline and its processors up to
  the decision. The connector `routing/<signal>` then sends each item one way.
- `<signal>/platform` and `<signal>/tenant` run the other processors. Their exporters are
  added by `applyPlatformConfig` and `applyTenantConfig`.
- If the collector needs only one of the two paths, that pipeline does everything itself
  and drops the data of the other one.

The Kubernetes-attributed resource namespace takes precedence over the metric `namespace`
label. The label only counts for trusted receivers, so nobody can send data into another
tenant. Data points that name a tenant there without belonging to it are dropped.
Inbound `hostel.*` attributes are discarded.

With `labels`, `addLabelLookup` first loads the labels into resource attributes. The name
wins, because it can never change; labels give the values that the name does not give.
Dropped and counted are:
- `filter/tenant-unknown-*`: data of a namespace that the collector does not know, so it
  cannot tell whether it is a tenant, and tenant namespaces claimed by an unknown sender.
- `filter/tenant-incomplete-*`: tenant data without a value for each label variable.
Args: collector, signal, toPlatform, toTenants, tenantNamespaceSelector,
tenantNamespaceRegex, labels, trustedSenders.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyTenantDecision" -}}
{{- $config := .collector.config }}
{{- $signal := .signal }}
{{- $s := include "opentelemetry-kube-stack.multiTenantSignal" $signal | fromYaml }}
{{- $a := printf "%s.attributes" $s.context }}
{{- $path := ternary "tenant" "platform" .toTenants }}
{{- $base := dig "service" "pipelines" $signal dict $config }}
{{- if not $base.receivers }}
{{- fail (printf "presets.%s%s requires a '%s' pipeline with receivers" $path (title $signal) $signal) }}
{{- end }}
{{- $regex := .tenantNamespaceRegex }}
{{- $labels := .labels }}
{{- if not (or $regex $labels.tenant) }}
{{- if .toPlatform }}
{{- fail (printf "platformDestination.exporters.%s requires tenantNamespaceSelector.pattern or labels.tenant; without them tenant %s would be exported to the platform backend" $signal $signal) }}
{{- end }}
{{- fail "tenantDestinations requires tenantNamespaceSelector.pattern or labels.tenant" }}
{{- end }}
{{- $ottlRegex := include "opentelemetry-kube-stack.ottlString" $regex }}
{{- $pushed := include "opentelemetry-kube-stack.pushedCondition" . }}

{{- $namespace := printf "%s[\"hostel.namespace\"]" $a }}
{{- $source := "resource.attributes[\"k8s.namespace.name\"]" }}
{{- /* The namespace that a series is about. It is in the resource once the lookup has grouped by it. */}}
{{- $object := ternary "resource.attributes[\"hostel.object.namespace\"]" (printf "%s[\"namespace\"]" $a) (not (empty $labels)) }}
{{- $sourceIsTenant := include "opentelemetry-kube-stack.isTenant" (dict "name" $source "regex" $regex "label" (ternary "resource.attributes[\"hostel.source.tenant\"]" "" (hasKey $labels "tenant"))) }}
{{- $objectIsTenant := include "opentelemetry-kube-stack.isTenant" (dict "name" $object "regex" $regex "label" (ternary "resource.attributes[\"hostel.object.tenant\"]" "" (hasKey $labels "tenant"))) }}
{{- $trusted := printf "resource.attributes[\"hostel.untrusted\"] == nil and not (%s)" $pushed }}
{{- $statements := list (printf "delete_matching_keys(%s, \"^hostel\\\\.\")" $a) }}
{{- if eq $signal "metrics" }}
{{- $statements = append $statements (printf "set(%s, %s) where %s and %s" $namespace $object $objectIsTenant $trusted) }}
{{- end }}
{{- $statements = append $statements (printf "set(%s, %s) where %s" $namespace $source $sourceIsTenant) }}
{{- $nameVariables := include "opentelemetry-kube-stack.patternVariables" .tenantNamespaceSelector | fromYaml }}
{{- $hasTenantGroup := and (eq (dig "matchType" "prefix" .tenantNamespaceSelector) "regex") (regexMatch `\(\?P?<tenant>` .tenantNamespaceSelector.pattern) }}
{{- /* With labels, a namespace can be a tenant although its name does not match. */}}
{{- $nameDecides := printf "%s != nil" $namespace }}
{{- if $labels.tenant }}
{{- $nameDecides = printf "IsMatch(%s, \"%s\")" $namespace $ottlRegex }}
{{- end }}
{{- range $name, $attribute := omit (include "opentelemetry-kube-stack.tenantVariables" .tenantNamespaceSelector | fromYaml) "namespace" }}
{{- $variable := printf "%s[\"%s\"]" $a $attribute }}
{{- if and $regex (hasKey $nameVariables $name) }}
{{- $value := printf "ExtractPatterns(%s, \"%s\")[\"%s\"]" $namespace $ottlRegex $name }}
{{- if and (eq $name "tenant") (not $hasTenantGroup) }}
{{- $value = $namespace }}
{{- end }}
{{- $statements = append $statements (printf "set(%s, %s) where %s" $variable $value $nameDecides) }}
{{- end }}
{{- if hasKey $labels $name }}
{{- $missing := printf "(%s == nil or %s == \"\")" $variable $variable }}
{{- $statements = append $statements (printf "set(%s, resource.attributes[\"hostel.source.%s\"]) where %s != nil and %s == %s and %s" $variable $name $namespace $namespace $source $missing) }}
{{- if eq $signal "metrics" }}
{{- $statements = append $statements (printf "set(%s, resource.attributes[\"hostel.object.%s\"]) where %s != nil and %s == %s and %s != %s and %s" $variable $name $namespace $namespace $object $namespace $source $missing) }}
{{- end }}
{{- end }}
{{- end }}
{{- $transform := printf "transform/tenant-%s" $signal }}
{{- $filter := printf "filter/%s-%s" $path $signal }}
{{- $claimFilter := "filter/claimed-namespace-metrics" }}
{{- $isPlatform := printf "%s[\"hostel.namespace\"] == nil" $a }}
{{- /* error_mode propagate: data is rejected rather than passed on without a decision. */}}
{{- $groups := list (dict "context" $s.context "statements" $statements) }}
{{- $untrusted := or (has "forward/scraped" $base.receivers) (include "opentelemetry-kube-stack.receivesPushedData" $base.receivers) }}
{{- if and (eq $signal "metrics") $untrusted (not $labels) }}
{{- $groups = append $groups (dict "context" "resource" "statements" (list "delete_matching_keys(resource.attributes, \"^hostel\\\\.\")")) }}
{{- end }}
{{- $processors := dict $transform (dict "error_mode" "propagate" $s.statements $groups) }}
{{- $decision := list $transform }}
{{- if and (eq $signal "metrics") $untrusted }}
{{- $_ := set $processors $claimFilter (dict "error_mode" "propagate" $s.conditions (list (dict "conditions" (list (printf "%s and %s" $isPlatform $objectIsTenant))))) }}
{{- $decision = append $decision $claimFilter }}
{{- end }}
{{- if not (and .toPlatform .toTenants) }}
{{- $_ := set $processors $filter (dict "error_mode" "propagate" $s.conditions (list (dict "conditions" (list (.toTenants | ternary $isPlatform (printf "not (%s)" $isPlatform)))))) }}
{{- $decision = append $decision $filter }}
{{- end }}
{{- if $labels }}
{{- $unknown := list }}
{{- if .trustedSenders }}
{{- $unknown = append $unknown (printf "resource.attributes[\"mt.no_pod\"] == true and %s == %s" $namespace $source) }}
{{- end }}
{{- if $labels.tenant }}
{{- $unknown = append $unknown (printf "%s and %s != nil and resource.attributes[\"hostel.source.known\"] == nil" $isPlatform $source) }}
{{- if eq $signal "metrics" }}
{{- $unknown = append $unknown (printf "%s and %s != nil and resource.attributes[\"hostel.object.known\"] == nil and %s" $isPlatform $object $trusted) }}
{{- end }}
{{- end }}
{{- $incomplete := list }}
{{- range $name := keys $labels | sortAlpha }}
{{- $incomplete = append $incomplete (printf "%s != nil and (%s[\"hostel.%s\"] == nil or %s[\"hostel.%s\"] == \"\")" $namespace $a $name $a $name) }}
{{- end }}
{{- range $reason, $conditions := dict "unknown" $unknown "incomplete" $incomplete }}
{{- if $conditions }}
{{- $name := printf "filter/tenant-%s-%s" $reason $signal }}
{{- $_ := set $processors $name (dict "error_mode" "propagate" $s.conditions (list (dict "conditions" $conditions))) }}
{{- $decision = append $decision $name }}
{{- end }}
{{- end }}
{{- $done := printf "transform/tenant-lookup-done-%s" $signal }}
{{- $_ := set $processors $done (dict "error_mode" "propagate" $s.statements (list (dict "context" "resource" "statements" (list "delete_matching_keys(resource.attributes, \"^hostel\\\\.\")")))) }}
{{- $decision = append $decision $done }}
{{- end }}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) $processors) }}

{{- /* `addPushedIdentity` must not see the other `k8s_attributes` of the lookup. */}}
{{- $placed := include "opentelemetry-kube-stack.insertAfterIdentity" (dict "processors" ($base.processors | default list) "insert" (list $transform)) | fromYamlArray }}
{{- $placed = include "opentelemetry-kube-stack.collector.addPushedIdentity" (dict "collector" .collector "receivers" $base.receivers "processors" $placed "signal" $signal "tenantNamespaceRegex" $regex "trustedSenders" .trustedSenders) | fromYamlArray }}
{{- if $labels }}
{{- $decision = concat (include "opentelemetry-kube-stack.collector.addLabelLookup" (dict "collector" .collector "signal" $signal "labels" $labels) | fromYamlArray) $decision }}
{{- end }}
{{- $all := list }}
{{- range $processor := $placed }}
{{- $all = eq $processor $transform | ternary (concat $all $decision) (append $all $processor) }}
{{- end }}
{{- $pipelines := $config.service.pipelines }}
{{- if and .toPlatform .toTenants }}
{{- $split := 0 }}
{{- range $i, $processor := $all }}
{{- if eq $processor (last $decision) }}
{{- $split = add1 $i | int }}
{{- end }}
{{- end }}
{{- $routing := printf "routing/%s" $signal }}
{{- $platform := printf "%s/platform" $signal }}
{{- $tenant := printf "%s/tenant" $signal }}
{{- $_ := set $config "connectors" (mustMergeOverwrite ($config.connectors | default dict) (dict $routing (dict "error_mode" "propagate" "default_pipelines" (list $tenant) "table" (list (dict "context" $s.context "condition" $isPlatform "pipelines" (list $platform)))))) }}
{{- $_ := set $pipelines (printf "%s/entry" $signal) (dict "receivers" (deepCopy $base.receivers) "processors" (slice $all 0 $split) "exporters" (list $routing)) }}
{{- $_ := set $pipelines $platform (dict "receivers" (list $routing) "processors" (slice $all $split)) }}
{{- $_ := set $pipelines $tenant (dict "receivers" (list $routing) "processors" (slice $all $split)) }}
{{- else }}
{{- $_ := set $pipelines (printf "%s/%s" $signal $path) (dict "receivers" (deepCopy $base.receivers) "processors" $all) }}
{{- end }}
{{- $config | toYaml }}
{{- end }}

{{/*
Adds the processors that load the labels of the namespaces from the Kubernetes API, and
returns their names. They set, as resource attributes:
- `hostel.source.<variable>` for the namespace that the data comes from,
- `hostel.object.<variable>` for the one that a series is about, from its `namespace` label.
  `k8s_attributes` only looks up resources, so the series are grouped by this label first,
  and `k8s.namespace.name` is replaced for the time of the lookup.
- `known` in both groups if the collector knows the namespace. Kubernetes sets the label
  `kubernetes.io/metadata.name` on every namespace.
A processor of its own reads only namespaces: annotations of a pod can set any attribute in
the main `k8s_attributes`. The collector starts only once it knows all namespaces. The
limit is long because with a short one, Collector 0.167.0 hangs forever when it is reached.
Args: collector, signal, labels.
*/}}
{{- define "opentelemetry-kube-stack.collector.addLabelLookup" -}}
{{- $config := .collector.config }}
{{- $s := include "opentelemetry-kube-stack.multiTenantSignal" .signal | fromYaml }}
{{- $component := get .collector._componentNames "k8sattributes" }}
{{- $lookups := dict }}
{{- range $group := list "source" "object" }}
{{- $extract := list (dict "tag_name" (printf "hostel.%s.known" $group) "key" "kubernetes.io/metadata.name" "from" "namespace") }}
{{- range $name, $key := $.labels }}
{{- $extract = append $extract (dict "tag_name" (printf "hostel.%s.%s" $group $name) "key" $key "from" "namespace") }}
{{- end }}
{{- /* The filter matches no pod, so that this does not watch the pods as well. */}}
{{- $lookup := mustMergeOverwrite (pick (get $config.processors $component | default dict) "auth_type" "context" | deepCopy) (dict
  "wait_for_metadata" true
  "wait_for_metadata_timeout" "24h"
  "filter" (dict "fields" (list (dict "key" "metadata.name" "op" "equals" "value" "none")))
  "pod_association" (list (dict "sources" (list (dict "from" "resource_attribute" "name" "hostel.none"))))
  "extract" (dict "metadata" list "labels" $extract)
) }}
{{- $_ := set $lookups $group $lookup }}
{{- end }}
{{- $clear := printf "transform/tenant-lookup-%s" .signal }}
{{- $sourceLookup := printf "%s/tenant-source" $component }}
{{- $clearResource := dict "context" "resource" "statements" (list "delete_matching_keys(resource.attributes, \"^hostel\\\\.(?:source|object|none)\")") }}
{{- $processors := dict $sourceLookup $lookups.source }}
{{- $names := list $clear $sourceLookup }}
{{- if eq .signal "metrics" }}
{{- $objectLookup := printf "%s/tenant-object" $component }}
{{- $group := "groupbyattrs/tenant-object" }}
{{- $swap := "transform/tenant-object-metrics" }}
{{- $back := "transform/tenant-source-metrics" }}
{{- $names = list $clear $sourceLookup $group $swap $objectLookup $back }}
{{- $_ := set $processors $clear (dict "error_mode" "propagate" "metric_statements" (list $clearResource (dict "context" "datapoint" "statements" (list
  "delete_matching_keys(datapoint.attributes, \"^hostel\\\\.\")"
  "set(datapoint.attributes[\"hostel.object.namespace\"], datapoint.attributes[\"namespace\"]) where datapoint.attributes[\"namespace\"] != nil and datapoint.attributes[\"namespace\"] != \"\""
)))) }}
{{- $_ := set $processors $group (dict "keys" (list "hostel.object.namespace")) }}
{{- $_ := set $processors $swap (dict "error_mode" "propagate" "metric_statements" (list (dict "context" "resource" "conditions" (list "resource.attributes[\"hostel.object.namespace\"] != nil") "statements" (list
  "set(resource.attributes[\"hostel.source.namespace\"], resource.attributes[\"k8s.namespace.name\"])"
  "set(resource.attributes[\"k8s.namespace.name\"], resource.attributes[\"hostel.object.namespace\"])"
)))) }}
{{- $_ := set $processors $objectLookup $lookups.object }}
{{- $_ := set $processors $back (dict "error_mode" "propagate" "metric_statements" (list (dict "context" "resource" "conditions" (list "resource.attributes[\"hostel.object.namespace\"] != nil") "statements" (list
  "delete_key(resource.attributes, \"k8s.namespace.name\")"
  "set(resource.attributes[\"k8s.namespace.name\"], resource.attributes[\"hostel.source.namespace\"]) where resource.attributes[\"hostel.source.namespace\"] != nil"
)))) }}
{{- else }}
{{- $_ := set $processors $clear (dict "error_mode" "propagate" $s.statements (list $clearResource)) }}
{{- end }}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) $processors) }}
{{- $names | toYaml }}
{{- end }}

{{/*
Adds the processors and exporters of `platformDestination` to the `<signal>/platform`
pipeline, which only gets data outside tenant namespaces.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyPlatformConfig" -}}
{{- $config := .collector.config }}
{{- $signal := .signal }}
{{- $exporterNames := include "opentelemetry-kube-stack.collector.addExporters" (dict "collector" .collector "config" $config "exporters" .exporters "kind" (printf "platform-%s" $signal) "valuesKey" (printf "platformDestination.exporters.%s" $signal)) | fromYamlArray }}
{{- $pipeline := get $config.service.pipelines (printf "%s/platform" $signal) }}
{{- $_ := set $pipeline "exporters" $exporterNames }}
{{- $steps := include "opentelemetry-kube-stack.destinationSteps" (dict "processors" .steps "signal" $signal "config" $config "valuesKey" "platformDestination") | fromYamlArray }}
{{- if .nearMissRegex }}
{{- include "opentelemetry-kube-stack.collector.applyNearMiss" (dict "config" $config "signal" $signal "regex" .nearMissRegex "steps" $steps) }}
{{- else if $steps }}
{{- $_ := set $pipeline "processors" (concat $pipeline.processors $steps) }}
{{- end }}
{{- $config | toYaml }}
{{- end }}

{{/*
Reports data in the `<signal>/platform` pipeline whose namespace only looks like a
tenant namespace. Data of tenants does not get there.
- `count/near-miss` counts the items per namespace, and `metrics/near-miss` writes the
  counts to the collector's log. Only names and numbers get there, no tenant data.
- With processors in `platformDestination`, `<signal>/platform` no longer exports itself.
  It passes the data on to `<signal>/platform-export`, which runs them. So they cannot hide
  a namespace from the report.
Args: config (modified), signal, regex, steps.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyNearMiss" -}}
{{- $config := .config }}
{{- $signal := .signal }}
{{- $s := include "opentelemetry-kube-stack.multiTenantSignal" $signal | fromYaml }}
{{- $regex := include "opentelemetry-kube-stack.ottlString" .regex }}
{{- $resourceCondition := printf "IsMatch(resource.attributes[\"k8s.namespace.name\"], \"%s\")" $regex }}
{{- $condition := $resourceCondition }}
{{- $metric := dict "description" "Items from namespaces that look like a tenant namespace" }}
{{- if eq $signal "metrics" }}
{{- $condition = printf "%s or IsMatch(datapoint.attributes[\"namespace\"], \"%s\")" $condition $regex }}
{{- /* Without a default, data points without the label would not be counted. */}}
{{- $_ := set $metric "attributes" (list (dict "key" "namespace" "default_value" "")) }}
{{- end }}
{{- $_ := set $metric "conditions" (list $condition) }}
{{- $connector := "count/near-miss" }}
{{- /* The connector counts all metrics unless `metrics` has an entry, hence one that never holds. */}}
{{- $countKey := eq $signal "metrics" | ternary "datapoints" "logs" }}
{{- $_ := set $config "connectors" (mustMergeOverwrite ($config.connectors | default dict) (dict $connector (dict
  $countKey (dict (printf "hostel.near_miss.%s" $countKey) $metric)
  "metrics" (dict "hostel.near_miss.metrics" (dict "conditions" (list "false")))
))) }}
{{- /* The resource holds the namespace of the source, the label that of the object. */}}
{{- /* The filter also stops the empty requests that the connector sends without a near miss. */}}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) (dict "filter/near-miss" (dict "error_mode" "ignore" "metric_conditions" (list (dict "conditions" (list "datapoint.attributes[\"namespace\"] == nil")))) "transform/near-miss" (dict "error_mode" "ignore" "metric_statements" (list (dict "context" "datapoint" "statements" (list
  (printf "set(datapoint.attributes[\"namespace\"], resource.attributes[\"k8s.namespace.name\"]) where %s" $resourceCondition)
)) (dict "context" "resource" "statements" (list "delete_matching_keys(resource.attributes, \".*\")")))))) }}
{{- $_ := set $config "exporters" (mustMergeOverwrite ($config.exporters | default dict) (dict "debug/near-miss" (dict "verbosity" "normal" "sampling_initial" 1 "sampling_thereafter" 100))) }}
{{- $pipelines := $config.service.pipelines }}
{{- $_ := set $pipelines "metrics/near-miss" (dict "receivers" (list $connector) "processors" (list "transform/near-miss" "filter/near-miss") "exporters" (list "debug/near-miss")) }}
{{- $platform := get $pipelines (printf "%s/platform" $signal) }}
{{- if .steps }}
{{- $forward := printf "forward/platform-%s" $signal }}
{{- $_ := set $config.connectors $forward dict }}
{{- $_ := set $pipelines (printf "%s/platform-export" $signal) (dict "receivers" (list $forward) "processors" .steps "exporters" $platform.exporters) }}
{{- $_ := set $platform "exporters" (list $forward $connector) }}
{{- else }}
{{- $_ := set $platform "exporters" (append $platform.exporters $connector) }}
{{- end }}
{{- end }}

{{/*
Template variables available in `tenantHeaders` and `tenantDestinations[].match`,
as a map of variable name to attribute: those of the pattern and those of `labels`.
Args: tenantNamespaceSelector.
*/}}
{{- define "opentelemetry-kube-stack.tenantVariables" -}}
{{- $vars := include "opentelemetry-kube-stack.patternVariables" . | fromYaml }}
{{- range $name, $key := .labels }}
{{- if $key }}
{{- $_ := set $vars $name (printf "hostel.%s" $name) }}
{{- end }}
{{- end }}
{{- $vars | toYaml }}
{{- end }}

{{/*
The variables that the namespace name gives: `namespace`, `tenant` (named group
`tenant`, otherwise the namespace name), and every other named group of a regex selector.
*/}}
{{- define "opentelemetry-kube-stack.patternVariables" -}}
{{- $vars := dict "namespace" "hostel.namespace" "tenant" "hostel.tenant" }}
{{- if eq (dig "matchType" "prefix" .) "regex" }}
{{- range $group := regexFindAll `\(\?P?<[A-Za-z_][A-Za-z0-9_]*>` .pattern -1 }}
{{- $name := regexReplaceAll `^\(\?P?<(.*)>$` $group "${1}" }}
{{- if eq $name "namespace" }}
{{- fail "tenantNamespaceSelector.pattern: the group name 'namespace' is reserved" }}
{{- end }}
{{- if ne $name "tenant" }}
{{- $_ := set $vars $name (printf "hostel.%s" $name) }}
{{- end }}
{{- end }}
{{- end }}
{{- $vars | toYaml }}
{{- end }}

{{/*
Renders a `tenantHeaders` / `tenantMetadata` value template such as "{tenant}-{env}"
as an OTTL value expression over the tenant attributes. `{tenant|upper}` and
`{tenant|lower}` change the case. Args: template, vars, valuesKey, attributes (OTTL
attributes path, e.g. `log.attributes`).
*/}}
{{- define "opentelemetry-kube-stack.tenantTemplateExpression" -}}
{{- /* Takes any text after `|`, so that a misspelled modifier fails instead of being sent. */}}
{{- $pattern := `\{[A-Za-z_][A-Za-z0-9_]*\s*(?:\|[^{}]*)?\}` }}
{{- $functions := dict "upper" "ToUpperCase" "lower" "ToLowerCase" }}
{{- $literals := regexSplit $pattern .template -1 }}
{{- $refs := regexFindAll $pattern .template -1 }}
{{- if not $refs }}
{{- fail (printf "%s must reference at least one variable, e.g. \"{tenant}\"" .valuesKey) }}
{{- end }}
{{- $parts := list }}
{{- range $i, $literal := $literals }}
{{- if $literal }}
{{- $parts = append $parts (printf "\"%s\"" (include "opentelemetry-kube-stack.ottlString" $literal)) }}
{{- end }}
{{- if lt $i (len $refs) }}
{{- $ref := splitList "|" (trimAll "{}" (index $refs $i)) }}
{{- $name := trim (first $ref) }}
{{- if not (hasKey $.vars $name) }}
{{- fail (printf "%s: unknown variable {%s}; available: %s" $.valuesKey $name (keys $.vars | sortAlpha | join ", ")) }}
{{- end }}
{{- $value := printf "%s[\"%s\"]" $.attributes (index $.vars $name) }}
{{- if rest $ref }}
{{- $modifier := trim (join "|" (rest $ref)) }}
{{- if not (hasKey $functions $modifier) }}
{{- fail (printf "%s: unknown modifier '%s' in %s; available: %s" $.valuesKey $modifier (index $refs $i) (keys $functions | sortAlpha | join ", ")) }}
{{- end }}
{{- $value = printf "%s(%s)" (get $functions $modifier) $value }}
{{- end }}
{{- $parts = append $parts $value }}
{{- end }}
{{- end }}
{{- if eq (len $parts) 1 }}
{{- index $parts 0 }}
{{- else }}
{{- printf "Concat([%s], \"\")" (join ", " $parts) }}
{{- end }}
{{- end }}

{{/*
Adds the tenant path for a signal (`metrics` or `logs`):
- `<signal>/tenant`, which `applyTenantDecision` has added, hands its data to the
  `routing/tenant-<signal>` connector.
- `<signal>/tenant-<destination>`: one per `tenantDestinations` entry with
  exporters for the signal (first match wins); splits requests per header value,
  runs the `processors` of the destination, which can read `hostel.*`, and exports with `tenantHeaders`. With `splitTenantQueues`, it hands them to
  `routing/tenant-<destination>-<signal>` instead, which spreads the tenants by a hash
  of their name over `<signal>/tenant-<destination>.<0-3>`. Each of these has its own
  copy of the OTLP exporters and so its own queue; other exporters are shared.
- `<signal>/tenant-unmatched`: tenant data without a destination (or matching a
  destination without exporters for the signal), counted by a sampled debug
  exporter and dropped.

The `hostel.*` attributes are removed before export.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyTenantConfig" -}}
{{- $config := .collector.config }}
{{- $signal := .signal }}
{{- $s := include "opentelemetry-kube-stack.multiTenantSignal" $signal | fromYaml }}
{{- $a := printf "%s.attributes" $s.context }}
{{- $vars := include "opentelemetry-kube-stack.tenantVariables" .tenantNamespaceSelector | fromYaml }}
{{- $cleanup := printf "transform/tenant-cleanup-%s" $signal }}
{{- $partitioning := printf "partitioning/tenant-%s" $signal }}
{{- $routing := printf "routing/tenant-%s" $signal }}
{{- $unmatched := printf "%s/tenant-unmatched" $signal }}

{{- /* Request metadata: one partition key per header (internal key) and per
`tenantMetadata` entry (its own name), shared across signals. */}}
{{- $headers := .headers | default dict }}
{{- $partitionKeys := dict }}
{{- $headerSettings := list }}
{{- range $i, $header := keys $headers | sortAlpha }}
{{- $key := printf "tenant_header_%d" $i }}
{{- $_ := set $partitionKeys $key (include "opentelemetry-kube-stack.tenantTemplateExpression" (dict "template" (index $headers $header) "vars" $vars "valuesKey" (printf "tenantHeaders.%s" $header) "attributes" $a)) }}
{{- $headerSettings = append $headerSettings (dict "action" "upsert" "key" $header "from_context" $key) }}
{{- end }}
{{- range $key, $template := (.metadata | default dict) }}
{{- if not (regexMatch `^[A-Za-z][A-Za-z0-9_.-]*$` $key) }}
{{- fail (printf "tenantMetadata.%s: keys must match ^[A-Za-z][A-Za-z0-9_.-]*$" $key) }}
{{- end }}
{{- if hasPrefix "tenant_header_" $key }}
{{- fail (printf "tenantMetadata.%s: the prefix 'tenant_header_' is reserved" $key) }}
{{- end }}
{{- if eq (lower $key) "tenant_queue" }}
{{- fail (printf "tenantMetadata.%s: the key 'tenant_queue' is reserved" $key) }}
{{- end }}
{{- $_ := set $partitionKeys $key (include "opentelemetry-kube-stack.tenantTemplateExpression" (dict "template" $template "vars" $vars "valuesKey" (printf "tenantMetadata.%s" $key) "attributes" $a)) }}
{{- end }}
{{- $metadataKeys := keys $partitionKeys | sortAlpha }}
{{- /* The first hex digit of the hash selects the queue: 0-3 the first one, c-f the last. */}}
{{- $queueKey := "tenant_queue" }}
{{- $queues := list "[0-3]" "[4-7]" "[89ab]" "[cdef]" }}
{{- $split := false }}
{{- if .splitQueues }}
{{- range $destination := .destinations }}
{{- range $exporter := (get $destination.exporters $signal | default list) }}
{{- if include "opentelemetry-kube-stack.splitsTenantQueue" (dict "type" $exporter.type "exporter" ($exporter.config | default dict)) }}
{{- $split = true }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- if $split }}
{{- $_ := set $partitionKeys $queueKey (printf "Substring(MD5(%s[\"hostel.tenant\"]), 0, 1)" $a) }}
{{- end }}

{{- $processors := dict
  $cleanup (dict "error_mode" "ignore" $s.statements (list (dict "context" $s.context "statements" (list (printf "delete_matching_keys(%s, \"^hostel\\\\.\")" $a)))))
}}
{{- if $partitionKeys }}
{{- $_ := set $processors $partitioning (dict "keys" $partitionKeys) }}
{{- end }}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) $processors) }}

{{- /* Header extension, shared across signals. */}}
{{- $extension := "headers_setter/tenant" }}
{{- $extra := dict }}
{{- if $headerSettings }}
{{- $_ := set $config "extensions" (mustMergeOverwrite ($config.extensions | default dict) (dict $extension (dict "headers" $headerSettings))) }}
{{- $_ := set $config.service "extensions" (append ($config.service.extensions | default list) $extension | uniq) }}
{{- $extra = dict "auth" (dict "authenticator" $extension) }}
{{- end }}

{{- /* Destinations. */}}
{{- $routes := list }}
{{- $destinationNames := list }}
{{- $pipelines := $config.service.pipelines }}
{{- $splitProcessors := list }}
{{- if $partitionKeys }}
{{- $splitProcessors = append $splitProcessors $partitioning }}
{{- end }}
{{- range $i, $destination := .destinations }}
{{- $name := required (printf "tenantDestinations[%d].name is required" $i) $destination.name }}
{{- if not (regexMatch `^[a-z0-9]([a-z0-9_-]*[a-z0-9])?$` $name) }}
{{- fail (printf "tenantDestinations[%d].name '%s' must match ^[a-z0-9]([a-z0-9_-]*[a-z0-9])?$" $i $name) }}
{{- end }}
{{- if has $name $destinationNames }}
{{- fail (printf "tenantDestinations: duplicate name '%s'" $name) }}
{{- end }}
{{- $destinationNames = append $destinationNames $name }}
{{- $exporters := get $destination.exporters $signal | default list }}
{{- $valuesKey := printf "tenantDestinations[%d].exporters.%s" $i $signal }}
{{- range $j, $exporter := $exporters }}
{{- $usesHeaders := and $headerSettings (ne $exporter.type "kafka") (ne (toString (dig "tenantHeaders" true $exporter)) "false") }}
{{- if and $usesHeaders (dig "config" "auth" false $exporter) }}
{{- fail (printf "%s[%d].config.auth is not supported with tenantHeaders: the headers use the exporter's auth extension; set static headers via config.headers, or set tenantHeaders: false on this exporter" $valuesKey $j) }}
{{- end }}
{{- if and $usesHeaders (dig "config" "wal" false $exporter) }}
{{- fail (printf "%s[%d].config.wal is not supported with tenantHeaders: the WAL drops the request metadata that carries the headers" $valuesKey $j) }}
{{- end }}
{{- end }}
{{- $conditions := list }}
{{- range $variable, $value := ($destination.match | default dict) }}
{{- if not (hasKey $vars $variable) }}
{{- fail (printf "tenantDestinations[%d].match: unknown variable '%s'; available: %s" $i $variable (keys $vars | sortAlpha | join ", ")) }}
{{- end }}
{{- $alternatives := list }}
{{- range $v := (kindIs "slice" $value | ternary $value (list $value)) }}
{{- $alternatives = append $alternatives (printf "%s[\"%s\"] == \"%s\"" $a (index $vars $variable) (include "opentelemetry-kube-stack.ottlString" (toString $v))) }}
{{- end }}
{{- $conditions = append $conditions (printf "(%s)" (join " or " $alternatives)) }}
{{- end }}
{{- $pipeline := $unmatched }}
{{- if $exporters }}
{{- $exporterNames := include "opentelemetry-kube-stack.collector.addExporters" (dict "collector" $.collector "config" $config "exporters" $exporters "kind" (printf "tenant-%s-%s" $name $signal) "valuesKey" $valuesKey "extra" $extra) | fromYamlArray }}
{{- if $metadataKeys }}
{{- range $exporterName := $exporterNames }}
{{- $exporterConfig := index $config.exporters $exporterName }}
{{- if (dig "sending_queue" "batch" false $exporterConfig) }}
{{- $_ := set $exporterConfig.sending_queue.batch "partition" (mustMergeOverwrite (dig "sending_queue" "batch" "partition" dict $exporterConfig) (dict "metadata_keys" $metadataKeys)) }}
{{- end }}
{{- end }}
{{- end }}
{{- $pipeline = printf "%s/tenant-%s" $signal $name }}
{{- $shared := list }}
{{- $copied := list }}
{{- range $exporterName := $exporterNames }}
{{- $type := splitList "/" $exporterName | first }}
{{- if and $split (include "opentelemetry-kube-stack.splitsTenantQueue" (dict "type" $type "exporter" (index $config.exporters $exporterName))) }}
{{- $copied = append $copied $exporterName }}
{{- else }}
{{- $shared = append $shared $exporterName }}
{{- end }}
{{- end }}
{{- if $copied }}
{{- $queueRouting := printf "routing/tenant-%s-%s" $name $signal }}
{{- $queueRoutes := list }}
{{- range $queue, $digits := $queues }}
{{- $queuePipeline := printf "%s.%d" $pipeline $queue }}
{{- $queueExporters := $shared }}
{{- range $exporterName := $copied }}
{{- $copy := printf "%s.%d" $exporterName $queue }}
{{- $copyConfig := include "opentelemetry-kube-stack.quarterOfQueue" (deepCopy (index $config.exporters $exporterName)) | fromYaml }}
{{- $_ := set $config.exporters $copy $copyConfig }}
{{- $queueExporters = append $queueExporters $copy }}
{{- end }}
{{- $_ := set $pipelines $queuePipeline (dict "receivers" (list $queueRouting) "processors" list "exporters" $queueExporters) }}
{{- $queueRoutes = append $queueRoutes (dict "condition" (printf "IsMatch(otelcol.client.metadata[\"%s\"][0], \"%s\")" $queueKey $digits) "pipelines" (list $queuePipeline)) }}
{{- end }}
{{- range $exporterName := $copied }}
{{- $_ := unset $config.exporters $exporterName }}
{{- end }}
{{- $_ := set $config "connectors" (mustMergeOverwrite ($config.connectors | default dict) (dict $queueRouting (dict "table" $queueRoutes))) }}
{{- $exporterNames = list $queueRouting }}
{{- end }}
{{- $steps := include "opentelemetry-kube-stack.destinationSteps" (dict "processors" $destination.processors "signal" $signal "config" $config "valuesKey" (printf "tenantDestinations[%d]" $i)) | fromYamlArray }}
{{- $_ := set $pipelines $pipeline (dict "receivers" (list $routing) "processors" (concat $splitProcessors $steps (list $cleanup)) "exporters" $exporterNames) }}
{{- end }}
{{- $routes = append $routes (dict "context" $s.context "condition" (($conditions | sortAlpha | join " and ") | default "true") "pipelines" (list $pipeline)) }}
{{- end }}
{{- $_ := set $config "exporters" (mustMergeOverwrite ($config.exporters | default dict) (dict "debug/tenant-unmatched" (dict "verbosity" "basic" "sampling_initial" 1 "sampling_thereafter" 100))) }}
{{- $_ := set $pipelines $unmatched (dict "receivers" (list $routing) "processors" (list $cleanup) "exporters" (list "debug/tenant-unmatched")) }}
{{- $_ := set $config "connectors" (mustMergeOverwrite ($config.connectors | default dict) (dict $routing (dict "error_mode" "ignore" "table" $routes "default_pipelines" (list $unmatched)))) }}

{{- $_ := set (get $pipelines (printf "%s/tenant" $signal)) "exporters" (list $routing) }}
{{- $config | toYaml }}
{{- end }}

{{/*
Applies the fork's node-local Prometheus presets (`presets.prometheus.kubelet`,
`presets.prometheus.kubeStateMetrics`, `presets.prometheus.collectors`) on top of the
upstream ones. Returns the collector config unchanged when none is enabled.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyMultiTenantPrometheusPresets" -}}
{{- $collector := .collector }}
{{- $prom := dig "presets" "prometheus" (dict) $collector }}
{{- range $preset := list "kubelet" "kubeStateMetrics" "collectors" }}
{{- if and (dig $preset "enabled" false $prom) (ne ($collector.mode | default "deployment") "daemonset") }}
{{- fail (printf "collector %q: presets.prometheus.%s requires `mode: daemonset`" ($collector.suffix | default "unnamed") $preset) }}
{{- end }}
{{- end }}
{{- if (dig "kubelet" "enabled" false $prom) }}
{{- $_ := set $collector "config" (include "opentelemetry-kube-stack.collector.applyPrometheusScrapeConfig" (dict "collector" $collector "configTemplate" "opentelemetry-kube-stack.collector.prometheusKubeletConfig" "receiverName" "prometheus/kubelet") | fromYaml) }}
{{- end }}
{{- if (dig "kubeStateMetrics" "enabled" false $prom) }}
{{- $ksm := $prom.kubeStateMetrics }}
{{- $_ := set $ksm "namespace" ($ksm.namespace | default .kubeStateMetricsNamespace) }}
{{- $_ := set $ksm "labelSelector" ($ksm.labelSelector | default (printf "app.kubernetes.io/name=kube-state-metrics,app.kubernetes.io/instance=%s" .Release.Name)) }}
{{- $_ := set $collector "config" (include "opentelemetry-kube-stack.collector.applyPrometheusScrapeConfig" (dict "collector" $collector "configTemplate" "opentelemetry-kube-stack.collector.prometheusKubeStateMetricsConfig" "receiverName" "prometheus/kube_state_metrics") | fromYaml) }}
{{- end }}
{{- if (dig "collectors" "enabled" false $prom) }}
{{- $_ := set $prom.collectors "namespace" .namespace }}
{{- $_ := set $collector "config" (include "opentelemetry-kube-stack.collector.applyPrometheusScrapeConfig" (dict "collector" $collector "configTemplate" "opentelemetry-kube-stack.collector.prometheusCollectorsConfig" "receiverName" "prometheus/collectors") | fromYaml) }}
{{- end }}
{{- $collector.config | toYaml }}
{{- end }}

{{/*
TLS settings of all kubelet connections, from `presets.kubeletTLS`.
*/}}
{{- define "opentelemetry-kube-stack.collector.kubeletTLS" -}}
{{- $tls := dig "presets" "kubeletTLS" dict . | default dict }}
ca_file: {{ $tls.caFile | default "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt" }}
insecure_skip_verify: {{ dig "insecureSkipVerify" true $tls }}
{{- end }}

{{/*
Kubelet's own /metrics endpoint on the local node (e.g. kubelet_volume_stats_*).
The cAdvisor preset scrapes the same instance and therefore needs another job
name: Prometheus-compatible backends keep one `target_info` per job and instance.
*/}}
{{- define "opentelemetry-kube-stack.collector.prometheusKubeletConfig" -}}
{{- $cfg := dig "presets" "prometheus" "kubelet" (dict) . }}
receivers:
  prometheus/kubelet:
    config:
      scrape_configs:
        - job_name: kubelet
          scheme: https
          metrics_path: /metrics
          scrape_interval: {{ dig "scrapeInterval" "30s" $cfg }}
          scrape_timeout: {{ dig "scrapeTimeout" "10s" $cfg }}
          authorization:
            type: Bearer
            credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token
          tls_config:
            {{- include "opentelemetry-kube-stack.collector.kubeletTLS" . | nindent 12 }}
          static_configs:
            - targets:
                - ${env:OTEL_K8S_NODE_IP}:{{ dig "port" 10250 $cfg }}
          relabel_configs:
            - target_label: node
              replacement: ${env:OTEL_K8S_NODE_NAME}
            - target_label: metrics_path
              replacement: /metrics
{{- end }}

{{/*
kube-state-metrics, scraped only by the collector on the node running it, so it
is scraped exactly once without a target allocator. Discovery is restricted to
the kube-state-metrics namespace so pods elsewhere (e.g. in tenant namespaces)
cannot impersonate it. `honor_labels` keeps the object `namespace` label that
tenant filtering and routing rely on.
*/}}
{{- define "opentelemetry-kube-stack.collector.prometheusKubeStateMetricsConfig" -}}
{{- $cfg := dig "presets" "prometheus" "kubeStateMetrics" (dict) . }}
receivers:
  prometheus/kube_state_metrics:
    config:
      scrape_configs:
        - job_name: kube-state-metrics
          honor_labels: true
          scrape_interval: {{ dig "scrapeInterval" "30s" $cfg }}
          scrape_timeout: {{ dig "scrapeTimeout" "10s" $cfg }}
          kubernetes_sd_configs:
            - role: pod
              namespaces:
                names:
                  - {{ $cfg.namespace | quote }}
              selectors:
                - role: pod
                  field: "spec.nodeName=${env:OTEL_K8S_NODE_NAME}"
                  label: {{ $cfg.labelSelector | quote }}
          relabel_configs:
            - source_labels: [__meta_kubernetes_pod_container_port_name]
              regex: {{ dig "portName" "http" $cfg | quote }}
              action: keep
            - source_labels: [__meta_kubernetes_pod_phase]
              regex: Running
              action: keep
{{- end }}

{{/*
The own metrics of the collectors on the local node. They contain the only counters of
dropped data. The operator names the port `metrics` and labels the pods.
*/}}
{{- define "opentelemetry-kube-stack.collector.prometheusCollectorsConfig" -}}
{{- $cfg := dig "presets" "prometheus" "collectors" (dict) . }}
receivers:
  prometheus/collectors:
    config:
      scrape_configs:
        - job_name: hostel-collector
          scrape_interval: {{ dig "scrapeInterval" "30s" $cfg }}
          scrape_timeout: {{ dig "scrapeTimeout" "10s" $cfg }}
          kubernetes_sd_configs:
            - role: pod
              namespaces:
                names:
                  - {{ $cfg.namespace | quote }}
              selectors:
                - role: pod
                  field: "spec.nodeName=${env:OTEL_K8S_NODE_NAME}"
                  label: "app.kubernetes.io/component=opentelemetry-collector,app.kubernetes.io/managed-by=opentelemetry-operator"
          relabel_configs:
            - source_labels: [__meta_kubernetes_pod_container_port_name]
              regex: metrics
              action: keep
            - source_labels: [__meta_kubernetes_pod_phase]
              regex: Running
              action: keep
            - source_labels: [__meta_kubernetes_namespace]
              target_label: namespace
            - source_labels: [__meta_kubernetes_pod_name]
              target_label: pod
            - source_labels: [__meta_kubernetes_pod_node_name]
              target_label: node
          metric_relabel_configs:
            # Its random `service_instance_id` would replace `instance` and start new series
            # after every restart.
            - source_labels: [__name__]
              regex: target_info
              action: drop
{{- end }}

{{/*
Returns the `platformMonitors.label` ("key=value") as a map with `key` and `value`.
*/}}
{{- define "opentelemetry-kube-stack.platformMonitorsLabel" -}}
{{- $parts := splitList "=" .label }}
{{- dict "key" (index $parts 0) "value" (index $parts 1) | toYaml }}
{{- end }}

{{/*
`platformMonitors`: adds a target allocator that picks up ServiceMonitors with the
platform label to the collector with `presets.platformMetrics`. Returns the
collector. Args: collector (merged), values (root values).
The admission policy in `platform-monitors.yaml` rejects the label in tenant
namespaces. It does not see monitors that existed before it, and Helm creates it
after the collector, but `protectMonitors` also drops all targets of monitors from
tenant namespaces.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyPlatformMonitors" -}}
{{- $collector := .collector }}
{{- $monitors := .values.platformMonitors | default dict }}
{{- if and $monitors.enabled (dig "presets" "platformMetrics" "enabled" false $collector) }}
{{- if hasKey (dig "targetAllocator" "prometheusCR" dict $collector) "serviceMonitorSelector" }}
{{- fail (printf "collector %q: targetAllocator.prometheusCR.serviceMonitorSelector cannot be combined with platformMonitors.enabled, which sets it from platformMonitors.label" ($collector.suffix | default "unnamed")) }}
{{- end }}
{{- $label := include "opentelemetry-kube-stack.platformMonitorsLabel" $monitors | fromYaml }}
{{- $defaults := dict }}
{{- if eq ($collector.mode | default "deployment") "daemonset" }}
{{- $_ := set $defaults "allocationStrategy" "per-node" }}
{{- end }}
{{- $_ := set $collector "targetAllocator" (mustMergeOverwrite $defaults (deepCopy ($collector.targetAllocator | default dict)) (dict
  "enabled" true
  "prometheusCR" (dict
    "enabled" true
    "serviceMonitorSelector" (dict "matchLabels" (dict $label.key $label.value))
    "denyFSAccessThroughSMs" true
  )
)) }}
{{- end }}
{{- $collector | toYaml }}
{{- end }}

{{/*
Sets a default scrape class for a target allocator that reads monitors. Its rules run
before those of each monitor, and a monitor cannot name another class, because there is
none (the values schema does not allow own classes).
- The targets of monitors from tenant namespaces are dropped. The author of a monitor
  can rewrite every label, also those of `target_info`, which overwrite the namespace of
  the scraped pod, and nothing runs after these rules. So the collector could not tell
  whose data it is. `__tmp_prometheus_job_name` is set by the Prometheus Operator library
  to "<kind>/<namespace>/<name>[/<index>]" of the monitor; `job` is already the service
  name at that point.
- Namespaces with the tenant label are excluded by selectors, because relabeling does not
  see the labels of the monitor's namespace.
- `k8s.*` labels of the scraped page are removed, see `protectScrapedNamespace`.
Returns the collector. Args: collector (merged), values (root values).
*/}}
{{- define "opentelemetry-kube-stack.collector.protectMonitors" -}}
{{- $collector := .collector }}
{{- $regex := include "opentelemetry-kube-stack.tenantNamespaceRegex" .values }}
{{- $presets := $collector.presets | default dict }}
{{- $routes := or (dig "platformMetrics" "enabled" false $presets) (dig "tenantMetrics" "enabled" false $presets) }}
{{- $allocator := $collector.targetAllocator | default dict }}
{{- $tenantLabel := (include "opentelemetry-kube-stack.tenantLabels" .values | fromYaml).tenant }}
{{- if and (or $regex $tenantLabel) $routes $allocator.enabled (dig "prometheusCR" "enabled" false $allocator) }}
{{- /* Prometheus matches the whole string. */}}
{{- if and $regex (ne (dig "matchType" "prefix" .values.tenantNamespaceSelector) "regex") }}
{{- $regex = printf "%s.*" $regex }}
{{- end }}
{{- $scrapeClass := dict "name" "hostel" "default" true "metricRelabelings" (list (dict "action" "labeldrop" "regex" "k8s\\..+")) }}
{{- if $regex }}
{{- $_ := set $scrapeClass "relabelings" (list
    (dict "sourceLabels" (list "__tmp_prometheus_job_name") "regex" "[^/]+/([^/]+)/.+" "targetLabel" "__tmp_monitor_namespace")
    (dict "sourceLabels" (list "__tmp_monitor_namespace") "regex" $regex "action" "drop")
) }}
{{- end }}
{{- $_ := set $allocator.prometheusCR "scrapeClasses" (list $scrapeClass) }}
{{- if $tenantLabel }}
{{- range $kind := list "podMonitor" "probe" "scrapeConfig" "serviceMonitor" }}
{{- $_ := set $allocator.prometheusCR (printf "%sNamespaceSelector" $kind) (dict "matchExpressions" (list (dict "key" $tenantLabel "operator" "DoesNotExist"))) }}
{{- end }}
{{- end }}
{{- end }}
{{- $collector | toYaml }}
{{- end }}

{{/*
Tolerations of a collector: its own (or those of defaultCRConfig), plus the control
plane taint with `presets.controlPlaneNodes`, so that own tolerations do not replace it.
*/}}
{{- define "opentelemetry-kube-stack.collector.tolerations" -}}
{{- $tolerations := .tolerations | default list }}
{{- if dig "presets" "controlPlaneNodes" "enabled" false . }}
{{- $tolerations = append $tolerations (dict "key" "node-role.kubernetes.io/control-plane" "operator" "Exists" "effect" "NoSchedule") | uniq }}
{{- end }}
{{- toYaml $tolerations }}
{{- end }}
