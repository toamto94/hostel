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
Adds `platformExporters` / `tenantExporters` entries to the collector config as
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
Adds a `metrics/tenant` pipeline that reuses the metrics pipeline's receivers and
processors, keeps only data points from tenant namespaces, and sends each tenant's
data in separate requests carrying the tenant ID in `tenantHeader`.

Tenant ID: the named group `tenant` of a regex selector, otherwise the namespace
name. The Kubernetes-attributed resource namespace takes precedence over the data
point `namespace` label, so data points cannot be routed into another tenant.
Any inbound `tenant.id` attribute is discarded.
*/}}
{{- define "opentelemetry-kube-stack.collector.applyTenantMetricsConfig" -}}
{{- $config := .collector.config }}
{{- $metrics := dig "service" "pipelines" "metrics" dict $config }}
{{- if not $metrics.receivers }}
{{- fail "presets.tenantMetrics requires a 'metrics' pipeline with receivers" }}
{{- end }}
{{- if not .tenantNamespaceRegex }}
{{- fail "tenantExporters requires tenantNamespaceSelector.pattern" }}
{{- end }}
{{- $header := required "tenantHeader is required" .tenantHeader }}
{{- range $i, $exporter := .exporters }}
{{- if (dig "config" "auth" false $exporter) }}
{{- fail (printf "tenantExporters[%d].config.auth is not supported: the tenant header uses the exporter's auth extension; set static headers via config.headers" $i) }}
{{- end }}
{{- if (dig "config" "wal" false $exporter) }}
{{- fail (printf "tenantExporters[%d].config.wal is not supported: the WAL drops the request metadata that carries the tenant ID" $i) }}
{{- end }}
{{- end }}
{{- $extension := "headers_setter/tenant" }}
{{- $extra := dict "auth" (dict "authenticator" $extension) }}
{{- $exporterNames := include "opentelemetry-kube-stack.collector.addExporters" (dict "config" $config "exporters" .exporters "kind" "tenant" "valuesKey" "tenantExporters" "extra" $extra) | fromYamlArray }}
{{- range $name := $exporterNames }}
{{- $exporterConfig := index $config.exporters $name }}
{{- if (dig "sending_queue" "batch" false $exporterConfig) }}
{{- $_ := set $exporterConfig.sending_queue.batch "partition" (mustMergeOverwrite (dig "sending_queue" "batch" "partition" dict $exporterConfig) (dict "metadata_keys" (list "tenant_id"))) }}
{{- end }}
{{- end }}
{{- $_ := set $config "extensions" (mustMergeOverwrite ($config.extensions | default dict) (dict $extension (dict "headers" (list (dict "action" "upsert" "key" $header "from_context" "tenant_id"))))) }}
{{- $_ := set $config.service "extensions" (append ($config.service.extensions | default list) $extension | uniq) }}
{{- $ottlRegex := include "opentelemetry-kube-stack.ottlString" .tenantNamespaceRegex }}
{{- $hasGroup := and (eq (dig "matchType" "prefix" .tenantNamespaceSelector) "regex") (regexMatch `\(\?P?<tenant>` .tenantNamespaceSelector.pattern) }}
{{- $statements := list "delete_key(datapoint.attributes, \"tenant.id\")" }}
{{- range $path := list "datapoint.attributes[\"namespace\"]" "resource.attributes[\"k8s.namespace.name\"]" }}
{{- $id := $path }}
{{- if $hasGroup }}
{{- $id = printf "ExtractPatterns(%s, \"%s\")[\"tenant\"]" $path $ottlRegex }}
{{- end }}
{{- $statements = append $statements (printf "set(datapoint.attributes[\"tenant.id\"], %s) where IsMatch(%s, \"%s\")" $id $path $ottlRegex) }}
{{- end }}
{{- $tenantProcessors := dict
  "transform/tenant" (dict "error_mode" "ignore" "metric_statements" (list (dict "context" "datapoint" "statements" $statements)))
  "filter/tenant" (dict "error_mode" "ignore" "metric_conditions" (list (dict "conditions" (list "datapoint.attributes[\"tenant.id\"] == nil"))))
  "partitioning/tenant" (dict "keys" (dict "tenant_id" "datapoint.attributes[\"tenant.id\"]"))
  "transform/tenant_cleanup" (dict "error_mode" "ignore" "metric_statements" (list (dict "context" "datapoint" "statements" (list "delete_key(datapoint.attributes, \"tenant.id\")"))))
}}
{{- $_ := set $config "processors" (mustMergeOverwrite ($config.processors | default dict) $tenantProcessors) }}
{{- $processors := list }}
{{- $inserted := false }}
{{- range $processor := ($metrics.processors | default list) }}
{{- if and (not $inserted) (or (eq $processor "batch") (hasPrefix "batch/" $processor)) }}
{{- $processors = concat $processors (list "transform/tenant" "filter/tenant") }}
{{- $inserted = true }}
{{- end }}
{{- $processors = append $processors $processor }}
{{- end }}
{{- if not $inserted }}
{{- $processors = concat $processors (list "transform/tenant" "filter/tenant") }}
{{- end }}
{{- $processors = concat $processors (list "partitioning/tenant" "transform/tenant_cleanup") }}
{{- $_ := set $config.service.pipelines "metrics/tenant" (dict "receivers" (deepCopy $metrics.receivers) "processors" $processors "exporters" $exporterNames) }}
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
