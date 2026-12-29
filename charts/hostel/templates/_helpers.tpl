{{- /*
Modified for hostel; based on the opentelemetry-kube-stack chart from
https://github.com/open-telemetry/opentelemetry-helm-charts (see NOTICE).
*/ -}}
{{/*
Expand the name of the chart.
*/}}
{{- define "opentelemetry-kube-stack.name" -}}
{{- default .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "opentelemetry-kube-stack.fullname" -}}
{{- if .fullnameOverride }}
{{- .fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}


{{/*
Add the opamp labels if they're enabled
*/}}
{{- define "opentelemetry-kube-stack.collectorOpAMPLabels" -}}
{{- if and .opAMPBridge.enabled .opAMPBridge.addReportingLabel }}
opentelemetry.io/opamp-reporting: "true"
{{- end }}
{{- if and .opAMPBridge.enabled .opAMPBridge.addManagedLabel }}
opentelemetry.io/opamp-managed: "true"
{{- end }}
{{- end }}

{{/*
Allow the release namespace to be overridden
*/}}
{{- define "opentelemetry-kube-stack.namespace" -}}
  {{- if .Values.namespaceOverride -}}
    {{- .Values.namespaceOverride -}}
  {{- else -}}
    {{- .Release.Namespace -}}
  {{- end -}}
{{- end -}}

{{/*
Print a map of key values in a YAML block. This is useful for labels and annotations.
*/}}
{{- define "opentelemetry-kube-stack.renderkv" -}}
{{- with . -}}
{{- range $key, $value := . -}}
{{- printf "\n%s: %s" $key $value }}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Render a deduped list of environment variables and 'extraEnvs'
*/}}
{{- define "opentelemetry-kube-stack.renderenvs" -}}
{{- $envMap := dict }}
{{- $valueFromMap := dict }}
{{- range $item := .extraEnvs }}
{{- if hasKey $item "value" }}
{{- $_ := set $envMap $item.name $item.value }}
{{- else }}
{{- $_ := set $valueFromMap $item.name $item.valueFrom }}
{{- end }}
{{- end }}
{{- range $item := .env }}
{{- if hasKey $item "value" }}
{{- $_ := set $envMap $item.name $item.value }}
{{- else }}
{{- $_ := set $valueFromMap $item.name $item.valueFrom }}
{{- end }}
{{- end }}
{{- range $key, $value := $envMap }}
- name: {{ $key }}
  value: {{ $value | quote }}
{{- end }}
{{- range $key, $value := $valueFromMap }}
- name: {{ $key }}
  valueFrom:
    {{- $value | toYaml | nindent 4 }}
{{- end }}
{{- end }}

{{/*
Create the name of the instrumentation to use
*/}}
{{- define "opentelemetry-kube-stack.instrumentation" -}}
{{- default .Release.Name .Values.instrumentation.name }}
{{- end }}

{{/*
Create the name of the bridge to create
*/}}
{{- define "opentelemetry-opamp-bridge.fullname" -}}
{{- default .Release.Name .opAMPBridge.name }}
{{- end }}

{{/*
Create the name of the clusterRole to use for the opampbridge
*/}}
{{- define "opentelemetry-opamp-bridge.clusterRoleName" -}}
{{- default (printf "%s-bridge" .Release.Name) .Values.opAMPBridge.clusterRole.name }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "opentelemetry-kube-stack.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "opentelemetry-kube-stack.labels" -}}
{{- $labels := dict -}}
{{- range $key, $value := .Values.commonLabels }}
{{- $_ := set $labels $key ($value | toString) }}
{{- end }}
{{- $_ := set $labels "helm.sh/chart" (include "opentelemetry-kube-stack.chart" .) -}}
{{- if .Chart.AppVersion -}}
{{- $_ := set $labels "app.kubernetes.io/version" (.Chart.AppVersion | toString) -}}
{{- end -}}
{{- $_ := set $labels "app.kubernetes.io/managed-by" (.Release.Service | toString) -}}
{{- $_ := set $labels "release" (.Release.Name | toString) -}}
{{- $out := list }}
{{- range $key := keys $labels | sortAlpha }}
{{- $out = append $out (printf "%s: %s" $key (get $labels $key | quote)) }}
{{- end }}
{{- join "\n" $out }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "opentelemetry-kube-stack.collectorFullname" -}}
{{- if .fullnameOverride }}
{{- .fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else if .collector.fullnameOverride }}
{{- .collector.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $suffix := default .Chart.Name (coalesce .collector.suffix "") }}
{{- if contains $suffix .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $suffix | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create the name of the clusterRole to use
*/}}
{{- define "opentelemetry-kube-stack.clusterRoleName" -}}
{{- default (printf "%s-collector" .Release.Name) .Values.clusterRole.name }}
{{- end }}

{{/*
Create the name of the clusterRoleBinding to use
*/}}
{{- define "opentelemetry-kube-stack.clusterRoleBindingName" -}}
{{- default (include "opentelemetry-kube-stack.fullname" .) .Values.clusterRole.clusterRoleBinding.name }}
{{- end }}

{{/*
List of deprecated Collector component type names that this chart accepts while
users migrate to the current lower_snake_case names.
*/}}
{{- define "opentelemetry-kube-stack.collector.componentRenames" -}}
- old: k8sattributes
  new: k8s_attributes
  section: processors
  pipeline: processors
- old: resourcedetection/env
  new: resource_detection/env
  section: processors
  pipeline: processors
- old: hostmetrics
  new: host_metrics
  section: receivers
  pipeline: receivers
- old: kubeletstats
  new: kubelet_stats
  section: receivers
  pipeline: receivers
- old: filelog
  new: file_log
  section: receivers
  pipeline: receivers
- old: k8sobjects
  new: k8s_objects
  section: receivers
  pipeline: receivers
{{- end }}

{{- define "opentelemetry-kube-stack.collector.componentNames" -}}
{{- $names := dict }}
{{- $renames := include "opentelemetry-kube-stack.collector.componentRenames" . | fromYamlArray }}
{{- range $rename := $renames }}
{{- $name := ternary $rename.new $rename.old $.rewriteDeprecatedComponentNames }}
{{- $_ := set $names $rename.old $name }}
{{- end }}
{{- $names | toYaml }}
{{- end }}

{{/*
Warnings for old component names in the values. The chart's own `daemon` and `logs` defaults
still use `resourcedetection/env`, like upstream, so that name gives no warning there.
*/}}
{{- define "opentelemetry-kube-stack.deprecations" -}}
{{- $warnings := list }}
{{- $renames := include "opentelemetry-kube-stack.collector.componentRenames" . | fromYamlArray }}
{{- range $collectorName, $collector := .Values.collectors }}
{{- $collector = (include "opentelemetry-kube-stack.mergeCollector" (dict "root" $ "collector" $collector) | fromYaml) }}
{{- if $collector.enabled }}
{{- $config := deepCopy ($collector.config | default dict) }}
{{- range $rename := $renames }}
{{- $oldName := $rename.old }}
{{- $newName := $rename.new }}
{{- $sectionName := $rename.section }}
{{- $pipelineName := $rename.pipeline }}
{{- $ownDefault := and (has $collectorName (list "daemon" "logs")) (eq $oldName "resourcedetection/env") }}
{{- $components := get $config $sectionName | default dict }}
{{- if and (hasKey $components $oldName) (not $ownDefault) }}
{{- $warnings = append $warnings (printf "[DEPRECATION] Collector %q: component %q has been renamed to %q. Update your values.yaml. Support for the old name will be removed in a future chart release." $collectorName $oldName $newName) }}
{{- end }}
{{- $pipelines := dig "service" "pipelines" dict $config }}
{{- range $signal, $pipeline := $pipelines }}
{{- if $pipeline }}
{{- $items := get $pipeline $pipelineName | default list }}
{{- if and (has $oldName $items) (not $ownDefault) }}
{{- $warnings = append $warnings (printf "[DEPRECATION] Collector %q: pipeline %q references renamed component %q. Use %q in your values.yaml. Support for the old name will be removed in a future chart release." $collectorName $signal $oldName $newName) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- join "\n" $warnings }}
{{- end }}

{{/*
Helpers for prometheus servicemonitors
*/}}
{{/* Prometheus specific stuff. */}}
{{/* Allow KubeVersion to be overridden. */}}
{{- define "opentelemetry-kube-stack.kubeVersion" -}}
  {{- default .Capabilities.KubeVersion.Version .Values.kubeVersionOverride -}}
{{- end -}}

{{/* Get value based on current Kubernetes version */}}
{{- define "opentelemetry-kube-stack.kubeVersionDefaultValue" -}}
  {{- $values := index . 0 -}}
  {{- $kubeVersion := index . 1 -}}
  {{- $old := index . 2 -}}
  {{- $new := index . 3 -}}
  {{- $default := index . 4 -}}
  {{- if kindIs "invalid" $default -}}
    {{- if semverCompare $kubeVersion (include "opentelemetry-kube-stack.kubeVersion" $values) -}}
      {{- print $new -}}
    {{- else -}}
      {{- print $old -}}
    {{- end -}}
  {{- else -}}
    {{- print $default }}
  {{- end -}}
{{- end -}}

{{/* Get value for kube-controller-manager depending on insecure scraping availability */}}
{{- define "opentelemetry-kube-stack.kubeControllerManager.insecureScrape" -}}
  {{- $values := index . 0 -}}
  {{- $insecure := index . 1 -}}
  {{- $secure := index . 2 -}}
  {{- $userValue := index . 3 -}}
  {{- include "opentelemetry-kube-stack.kubeVersionDefaultValue" (list $values ">= 1.22-0" $insecure $secure $userValue) -}}
{{- end -}}

{{/* Get value for kube-scheduler depending on insecure scraping availability */}}
{{- define "opentelemetry-kube-stack.kubeScheduler.insecureScrape" -}}
  {{- $values := index . 0 -}}
  {{- $insecure := index . 1 -}}
  {{- $secure := index . 2 -}}
  {{- $userValue := index . 3 -}}
  {{- include "opentelemetry-kube-stack.kubeVersionDefaultValue" (list $values ">= 1.23-0" $insecure $secure $userValue) -}}
{{- end -}}

{{/*
Merges defaultCRConfig into a collector, respecting the collector's
inheritDefaultCRConfig flag. Returns the merged collector as YAML.
Callers must use fromYaml to get a dict.
- inheritDefaultCRConfig: true (default): full mergeOverwrite of defaultCRConfig onto the collector.
- inheritDefaultCRConfig: false: the collector inherits structural defaults (env,
  resources, image, clusterRoleBinding, ...) but not the shared config,
  presets, scrape_configs_file, or targetAllocator.enabled. The collector
  defines its own config and can only use the presets it explicitly enables.
*/}}
{{- define "opentelemetry-kube-stack.mergeCollector" -}}
{{- $root := .root -}}
{{- include "opentelemetry-kube-stack.removedValues" $root.Values -}}
{{- $collector := deepCopy .collector -}}
{{- $isolated := and $root.Values.defaultCRConfig.enabled (eq (dig "inheritDefaultCRConfig" true $collector) false) -}}
{{- if and $root.Values.defaultCRConfig.enabled (not $isolated) -}}
{{- $collector = (mergeOverwrite (deepCopy $root.Values.defaultCRConfig) $collector) -}}
{{- else if $root.Values.defaultCRConfig.enabled -}}
{{- $base := deepCopy $root.Values.defaultCRConfig -}}
{{- $_ := unset $base "config" -}}
{{- $_ := unset $base "presets" -}}
{{- $_ := unset $base "scrape_configs_file" -}}
{{- $_ := unset $base "targetAllocator" -}}
{{- $collector = (mergeOverwrite $base $collector) -}}

{{- end -}}
{{- $collector = include "opentelemetry-kube-stack.collector.applyPlatformMonitors" (dict "collector" $collector "values" $root.Values) | fromYaml -}}
{{- include "opentelemetry-kube-stack.collector.protectMonitors" (dict "collector" $collector "values" $root.Values) -}}
{{- end }}

{{/*
List of upstream community OpenTelemetry Collector distributions that do NOT include
the profiling receiver. Among community images only `opentelemetry-collector-ebpf-profiler`
ships the receiver; custom/vendor distributions pass through.
Consumed by NOTES.txt to fail-fast when the profiling preset
is enabled with an incompatible community image.
See https://github.com/open-telemetry/opentelemetry-collector-releases/tree/main/distributions
*/}}
{{- define "opentelemetry-kube-stack.profilingUnsupportedImages" -}}
- opentelemetry-collector
- opentelemetry-collector-contrib
- opentelemetry-collector-k8s
- opentelemetry-collector-otlp
{{- end }}

{{/* Sets default scrape limits for servicemonitor */}}
{{- define "opentelemetry-kube-stack.servicemonitor.scrapeLimits" -}}
{{- with .sampleLimit }}
sampleLimit: {{ . }}
{{- end }}
{{- with .targetLimit }}
targetLimit: {{ . }}
{{- end }}
{{- with .labelLimit }}
labelLimit: {{ . }}
{{- end }}
{{- with .labelNameLengthLimit }}
labelNameLengthLimit: {{ . }}
{{- end }}
{{- with .labelValueLengthLimit }}
labelValueLengthLimit: {{ . }}
{{- end }}
{{- end -}}

{{/*
Builds the OTEL_RESOURCE_ATTRIBUTES value for a collector from the k8s downward API
attributes, the top-level and per-collector resourceAttributes, and clusterName.
A k8s.cluster.name set in resourceAttributes takes precedence over clusterName.
*/}}
{{- define "opentelemetry-kube-stack.collector.resourceAttributesEnv" -}}
{{- $reserved := list "k8s.pod.name" "k8s.namespace.name" "k8s.node.name" "host.name" "k8s.node.ip" "k8s.pod.ip" }}
{{- $attributes := list "k8s.pod.name=$(OTEL_K8S_POD_NAME)" "k8s.namespace.name=$(OTEL_K8S_NAMESPACE)" "k8s.node.name=$(OTEL_K8S_NODE_NAME)" "host.name=$(OTEL_K8S_NODE_NAME)" "k8s.node.ip=$(OTEL_K8S_NODE_IP)" "k8s.pod.ip=$(OTEL_K8S_POD_IP)" }}
{{- $resourceAttributes := mustMergeOverwrite (deepCopy (.root.Values.resourceAttributes | default dict)) (.collector.resourceAttributes | default dict) }}
{{- if and .root.Values.clusterName (not (hasKey $resourceAttributes "k8s.cluster.name")) }}
{{- $attributes = append $attributes (printf "k8s.cluster.name=%s" .root.Values.clusterName) }}
{{- end }}
{{- range $key := keys $resourceAttributes | sortAlpha }}
{{- if not (has $key $reserved) }}
{{- $attributes = append $attributes (printf "%s=%v" $key (get $resourceAttributes $key)) }}
{{- end }}
{{- end }}
{{- join "," $attributes }}
{{- end }}

{{/*
Builds the OTEL_RESOURCE_ATTRIBUTES value for the OpAMP Bridge from top-level
resourceAttributes and clusterName. A k8s.cluster.name set in resourceAttributes
takes precedence over clusterName. When resourceAttributes is empty, output matches
the previous hardcoded k8s.cluster.name={{ clusterName }} string.
*/}}
{{- define "opentelemetry-kube-stack.bridge.resourceAttributesEnv" -}}
{{- $attributes := list }}
{{- $resourceAttributes := .Values.resourceAttributes | default dict }}
{{- if and .Values.clusterName (not (hasKey $resourceAttributes "k8s.cluster.name")) }}
{{- $attributes = append $attributes (printf "k8s.cluster.name=%s" .Values.clusterName) }}
{{- end }}
{{- range $key := keys $resourceAttributes | sortAlpha }}
{{- $attributes = append $attributes (printf "%s=%v" $key (get $resourceAttributes $key)) }}
{{- end }}
{{- join "," $attributes }}
{{- end }}
