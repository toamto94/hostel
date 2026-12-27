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
{{- printf "^(?:%s)$" $pattern }}
{{- else }}
{{- fail (printf "tenantNamespaceSelector.matchType must be 'prefix' or 'regex', got '%s'" $matchType) }}
{{- end }}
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
exporters, kind, valuesKey, extra (config merged into every exporter).
*/}}
{{- define "opentelemetry-kube-stack.collector.addExporters" -}}
{{- $names := list }}
{{- $all := .config.exporters | default dict }}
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
{{- $_ := set $all $exporterName (mustMergeOverwrite $exporterConfig (deepCopy ($.extra | default dict))) }}
{{- $names = append $names $exporterName }}
{{- end }}
{{- $_ := set .config "exporters" $all }}
{{- $names | toYaml }}
{{- end }}

{{/*
Adds a `metrics/platform` pipeline that reuses the metrics pipeline's receivers and
processors, drops data points from tenant namespaces, and exports to all platform exporters.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyPlatformMetricsConfig" -}}
{{- $config := .collector.config }}
{{- $metrics := dig "service" "pipelines" "metrics" dict $config }}
{{- if not $metrics.receivers }}
{{- fail "presets.platformMetrics requires a 'metrics' pipeline with receivers" }}
{{- end }}
{{- if not .tenantNamespaceRegex }}
{{- fail "platformExporters requires tenantNamespaceSelector.pattern; without it tenant metrics would be exported to the platform backend" }}
{{- end }}
{{- $exporterNames := include "opentelemetry-kube-stack.collector.addExporters" (dict "config" $config "exporters" .exporters "kind" "platform" "valuesKey" "platformExporters") | fromYamlArray }}
{{- $processors := list }}
{{- $ottlRegex := include "opentelemetry-kube-stack.ottlString" .tenantNamespaceRegex }}
{{- $condition := printf "IsMatch(resource.attributes[\"k8s.namespace.name\"], \"%s\") or IsMatch(datapoint.attributes[\"namespace\"], \"%s\")" $ottlRegex $ottlRegex }}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) (dict "filter/platform" (dict "error_mode" "ignore" "metric_conditions" (list (dict "conditions" (list $condition)))))) }}
{{- $inserted := false }}
{{- range $processor := ($metrics.processors | default list) }}
{{- if and (not $inserted) (or (eq $processor "batch") (hasPrefix "batch/" $processor)) }}
{{- $processors = append $processors "filter/platform" }}
{{- $inserted = true }}
{{- end }}
{{- $processors = append $processors $processor }}
{{- end }}
{{- if not $inserted }}
{{- $processors = append $processors "filter/platform" }}
{{- end }}
{{- $_ := set $config.service.pipelines "metrics/platform" (dict "receivers" (deepCopy $metrics.receivers) "processors" $processors "exporters" $exporterNames) }}
{{- $config | toYaml }}
{{- end }}

{{/*
Template variables available in `tenantHeaders` and `tenantDestinations[].match`,
as a map of variable name to data point attribute: `namespace`, `tenant` (named
group `tenant`, otherwise the namespace name), and every other named group of a
regex selector.
*/}}
{{- define "opentelemetry-kube-stack.tenantVariables" -}}
{{- $vars := dict "namespace" "mt.ns" "tenant" "mt.tenant" }}
{{- if eq (dig "matchType" "prefix" .) "regex" }}
{{- range $group := regexFindAll `\(\?P?<[A-Za-z_][A-Za-z0-9_]*>` .pattern -1 }}
{{- $name := regexReplaceAll `^\(\?P?<(.*)>$` $group "${1}" }}
{{- if eq $name "namespace" }}
{{- fail "tenantNamespaceSelector.pattern: the group name 'namespace' is reserved" }}
{{- end }}
{{- if ne $name "tenant" }}
{{- $_ := set $vars $name (printf "mt.g.%s" $name) }}
{{- end }}
{{- end }}
{{- end }}
{{- $vars | toYaml }}
{{- end }}

{{/*
Renders a `tenantHeaders` value template such as "{tenant}-{env}" as an OTTL value
expression over the tenant attributes. Args: template, vars, header.
*/}}
{{- define "opentelemetry-kube-stack.tenantHeaderExpression" -}}
{{- $pattern := `\{[A-Za-z_][A-Za-z0-9_]*\}` }}
{{- $literals := regexSplit $pattern .template -1 }}
{{- $refs := regexFindAll $pattern .template -1 }}
{{- if not $refs }}
{{- fail (printf "tenantHeaders.%s must reference at least one variable, e.g. \"{tenant}\"" .header) }}
{{- end }}
{{- $parts := list }}
{{- range $i, $literal := $literals }}
{{- if $literal }}
{{- $parts = append $parts (printf "\"%s\"" (include "opentelemetry-kube-stack.ottlString" $literal)) }}
{{- end }}
{{- if lt $i (len $refs) }}
{{- $name := trimAll "{}" (index $refs $i) }}
{{- if not (hasKey $.vars $name) }}
{{- fail (printf "tenantHeaders.%s: unknown variable {%s}; available: %s" $.header $name (keys $.vars | sortAlpha | join ", ")) }}
{{- end }}
{{- $parts = append $parts (printf "datapoint.attributes[\"%s\"]" (index $.vars $name)) }}
{{- end }}
{{- end }}
{{- if eq (len $parts) 1 }}
{{- index $parts 0 }}
{{- else }}
{{- printf "Concat([%s], \"\")" (join ", " $parts) }}
{{- end }}
{{- end }}

{{/*
Adds the tenant metrics path:
- `metrics/tenant`: same receivers and processors as `metrics`; before `batch` it
  derives the tenant attributes (`mt.*`) and drops non-tenant data points, then
  hands data to the `routing/tenant` connector.
- `metrics/tenant-<destination>`: one per `tenantDestinations` entry (first match
  wins); splits requests per header value and exports with `tenantHeaders`.
- `metrics/tenant-unmatched`: tenant data without a destination, counted by a
  sampled debug exporter and dropped.

The Kubernetes-attributed resource namespace takes precedence over the data
point `namespace` label, so data points cannot be routed into another tenant.
Inbound `mt.*` attributes are discarded and the attributes are removed before export.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyTenantMetricsConfig" -}}
{{- $config := .collector.config }}
{{- $metrics := dig "service" "pipelines" "metrics" dict $config }}
{{- if not $metrics.receivers }}
{{- fail "presets.tenantMetrics requires a 'metrics' pipeline with receivers" }}
{{- end }}
{{- if not .tenantNamespaceRegex }}
{{- fail "tenantDestinations requires tenantNamespaceSelector.pattern" }}
{{- end }}
{{- $vars := include "opentelemetry-kube-stack.tenantVariables" .tenantNamespaceSelector | fromYaml }}
{{- $regex := include "opentelemetry-kube-stack.ottlString" .tenantNamespaceRegex }}
{{- $hasTenantGroup := and (eq (dig "matchType" "prefix" .tenantNamespaceSelector) "regex") (regexMatch `\(\?P?<tenant>` .tenantNamespaceSelector.pattern) }}

{{- /* Headers: one partition/metadata key per header. */}}
{{- $headers := .headers | default dict }}
{{- $partitionKeys := dict }}
{{- $headerSettings := list }}
{{- range $i, $header := keys $headers | sortAlpha }}
{{- $key := printf "tenant_header_%d" $i }}
{{- $_ := set $partitionKeys $key (include "opentelemetry-kube-stack.tenantHeaderExpression" (dict "template" (index $headers $header) "vars" $vars "header" $header)) }}
{{- $headerSettings = append $headerSettings (dict "action" "upsert" "key" $header "from_context" $key) }}
{{- end }}
{{- $metadataKeys := keys $partitionKeys | sortAlpha }}

{{- /* Tenant attributes, filter and cleanup. */}}
{{- $statements := list
  "delete_matching_keys(datapoint.attributes, \"^mt\\\\.\")"
  (printf "set(datapoint.attributes[\"mt.ns\"], datapoint.attributes[\"namespace\"]) where IsMatch(datapoint.attributes[\"namespace\"], \"%s\")" $regex)
  (printf "set(datapoint.attributes[\"mt.ns\"], resource.attributes[\"k8s.namespace.name\"]) where IsMatch(resource.attributes[\"k8s.namespace.name\"], \"%s\")" $regex)
}}
{{- if $hasTenantGroup }}
{{- $statements = append $statements (printf "set(datapoint.attributes[\"mt.tenant\"], ExtractPatterns(datapoint.attributes[\"mt.ns\"], \"%s\")[\"tenant\"]) where datapoint.attributes[\"mt.ns\"] != nil" $regex) }}
{{- else }}
{{- $statements = append $statements "set(datapoint.attributes[\"mt.tenant\"], datapoint.attributes[\"mt.ns\"]) where datapoint.attributes[\"mt.ns\"] != nil" }}
{{- end }}
{{- range $name, $attribute := $vars }}
{{- if hasPrefix "mt.g." $attribute }}
{{- $statements = append $statements (printf "set(datapoint.attributes[\"%s\"], ExtractPatterns(datapoint.attributes[\"mt.ns\"], \"%s\")[\"%s\"]) where datapoint.attributes[\"mt.ns\"] != nil" $attribute $regex $name) }}
{{- end }}
{{- end }}
{{- $processors := dict
  "transform/tenant" (dict "error_mode" "ignore" "metric_statements" (list (dict "context" "datapoint" "statements" $statements)))
  "filter/tenant" (dict "error_mode" "ignore" "metric_conditions" (list (dict "conditions" (list "datapoint.attributes[\"mt.ns\"] == nil"))))
  "transform/tenant_cleanup" (dict "error_mode" "ignore" "metric_statements" (list (dict "context" "datapoint" "statements" (list "delete_matching_keys(datapoint.attributes, \"^mt\\\\.\")"))))
}}
{{- if $partitionKeys }}
{{- $_ := set $processors "partitioning/tenant" (dict "keys" $partitionKeys) }}
{{- end }}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) $processors) }}

{{- /* Header extension. */}}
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
{{- $destinationProcessors := list }}
{{- if $partitionKeys }}
{{- $destinationProcessors = append $destinationProcessors "partitioning/tenant" }}
{{- end }}
{{- $destinationProcessors = append $destinationProcessors "transform/tenant_cleanup" }}
{{- range $i, $destination := .destinations }}
{{- $name := required (printf "tenantDestinations[%d].name is required" $i) $destination.name }}
{{- if not (regexMatch `^[a-z0-9]([a-z0-9_-]*[a-z0-9])?$` $name) }}
{{- fail (printf "tenantDestinations[%d].name '%s' must match ^[a-z0-9]([a-z0-9_-]*[a-z0-9])?$" $i $name) }}
{{- end }}
{{- if has $name $destinationNames }}
{{- fail (printf "tenantDestinations: duplicate name '%s'" $name) }}
{{- end }}
{{- $destinationNames = append $destinationNames $name }}
{{- if not $destination.exporters }}
{{- fail (printf "tenantDestinations[%d].exporters must not be empty" $i) }}
{{- end }}
{{- range $j, $exporter := $destination.exporters }}
{{- if and $headerSettings (dig "config" "auth" false $exporter) }}
{{- fail (printf "tenantDestinations[%d].exporters[%d].config.auth is not supported with tenantHeaders: the headers use the exporter's auth extension; set static headers via config.headers" $i $j) }}
{{- end }}
{{- if and $headerSettings (dig "config" "wal" false $exporter) }}
{{- fail (printf "tenantDestinations[%d].exporters[%d].config.wal is not supported with tenantHeaders: the WAL drops the request metadata that carries the headers" $i $j) }}
{{- end }}
{{- end }}
{{- $exporterNames := include "opentelemetry-kube-stack.collector.addExporters" (dict "config" $config "exporters" $destination.exporters "kind" (printf "tenant-%s" $name) "valuesKey" (printf "tenantDestinations[%d].exporters" $i) "extra" $extra) | fromYamlArray }}
{{- if $metadataKeys }}
{{- range $exporterName := $exporterNames }}
{{- $exporterConfig := index $config.exporters $exporterName }}
{{- if (dig "sending_queue" "batch" false $exporterConfig) }}
{{- $_ := set $exporterConfig.sending_queue.batch "partition" (mustMergeOverwrite (dig "sending_queue" "batch" "partition" dict $exporterConfig) (dict "metadata_keys" $metadataKeys)) }}
{{- end }}
{{- end }}
{{- end }}
{{- $conditions := list }}
{{- range $variable, $value := ($destination.match | default dict) }}
{{- if not (hasKey $vars $variable) }}
{{- fail (printf "tenantDestinations[%d].match: unknown variable '%s'; available: %s" $i $variable (keys $vars | sortAlpha | join ", ")) }}
{{- end }}
{{- $alternatives := list }}
{{- range $v := (kindIs "slice" $value | ternary $value (list $value)) }}
{{- $alternatives = append $alternatives (printf "datapoint.attributes[\"%s\"] == \"%s\"" (index $vars $variable) (include "opentelemetry-kube-stack.ottlString" (toString $v))) }}
{{- end }}
{{- $conditions = append $conditions (printf "(%s)" (join " or " $alternatives)) }}
{{- end }}
{{- $pipeline := printf "metrics/tenant-%s" $name }}
{{- $routes = append $routes (dict "context" "datapoint" "condition" (($conditions | sortAlpha | join " and ") | default "true") "pipelines" (list $pipeline)) }}
{{- $_ := set $pipelines $pipeline (dict "receivers" (list "routing/tenant") "processors" $destinationProcessors "exporters" $exporterNames) }}
{{- end }}
{{- $_ := set $config "exporters" (mustMergeOverwrite $config.exporters (dict "debug/tenant-unmatched" (dict "verbosity" "basic" "sampling_initial" 1 "sampling_thereafter" 100))) }}
{{- $_ := set $pipelines "metrics/tenant-unmatched" (dict "receivers" (list "routing/tenant") "processors" (list "transform/tenant_cleanup") "exporters" (list "debug/tenant-unmatched")) }}
{{- $_ := set $config "connectors" (mustMergeOverwrite ($config.connectors | default dict) (dict "routing/tenant" (dict "error_mode" "ignore" "table" $routes "default_pipelines" (list "metrics/tenant-unmatched")))) }}

{{- /* Entry pipeline. */}}
{{- $entryProcessors := list }}
{{- $inserted := false }}
{{- range $processor := ($metrics.processors | default list) }}
{{- if and (not $inserted) (or (eq $processor "batch") (hasPrefix "batch/" $processor)) }}
{{- $entryProcessors = concat $entryProcessors (list "transform/tenant" "filter/tenant") }}
{{- $inserted = true }}
{{- end }}
{{- $entryProcessors = append $entryProcessors $processor }}
{{- end }}
{{- if not $inserted }}
{{- $entryProcessors = concat $entryProcessors (list "transform/tenant" "filter/tenant") }}
{{- end }}
{{- $_ := set $pipelines "metrics/tenant" (dict "receivers" (deepCopy $metrics.receivers) "processors" $entryProcessors "exporters" (list "routing/tenant")) }}
{{- $config | toYaml }}
{{- end }}

{{/*
Applies the fork's node-local Prometheus presets (`presets.prometheus.kubelet`,
`presets.prometheus.kubeStateMetrics`) on top of the upstream ones. Returns the
collector config unchanged when neither is enabled.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyMultiTenantPrometheusPresets" -}}
{{- $collector := .collector }}
{{- $prom := dig "presets" "prometheus" (dict) $collector }}
{{- range $preset := list "kubelet" "kubeStateMetrics" }}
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
{{- $collector.config | toYaml }}
{{- end }}

{{/*
Kubelet's own /metrics endpoint on the local node (e.g. kubelet_volume_stats_*).
The `metrics_path` label keeps its `up` series distinct from the cAdvisor job,
which uses the same job name and instance.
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
            ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
            insecure_skip_verify: true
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
