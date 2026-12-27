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
{{- $exporterNames := list }}
{{- $exporters := $config.exporters | default dict }}
{{- range $i, $exporter := .exporters }}
{{- $name := required (printf "platformExporters[%d].name is required" $i) $exporter.name }}
{{- $type := required (printf "platformExporters[%d].type is required" $i) $exporter.type }}
{{- $exporterName := printf "%s/platform-%s" $type $name }}
{{- if has $exporterName $exporterNames }}
{{- fail (printf "platformExporters: duplicate exporter '%s'" $exporterName) }}
{{- end }}
{{- $exporterConfig := deepCopy ($exporter.config | default dict) }}
{{- if $exporter.endpoint }}
{{- $_ := set $exporterConfig "endpoint" $exporter.endpoint }}
{{- end }}
{{- $_ := set $exporters $exporterName $exporterConfig }}
{{- $exporterNames = append $exporterNames $exporterName }}
{{- end }}
{{- $_ := set $config "exporters" $exporters }}
{{- $processors := list }}
{{- $ottlRegex := .tenantNamespaceRegex | replace "\\" "\\\\" | replace "\"" "\\\"" }}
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
