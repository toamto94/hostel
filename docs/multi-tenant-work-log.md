# hostel work log

## Resume here

Last updated: 2026-12-29.

**Current phase:** metrics and logs are complete end to end: Prometheus-native
metric sources, container log files (dedicated `logs` daemonset), OTLP and
Kubernetes events (daemon); platform path (`platformExporters.<signal>`) and a
generic tenant path: named regex groups as variables, `tenantHeaders`
templates, `tenantMetadata` for metadata-driven exporters (e.g. Kafka topic
per tenant), `tenantDestinations` with per-signal exporters and per-exporter
`tenantHeaders: false`. Validated with the real 0.167.0 contrib Collector
(see "Local validation recipe") and in a kind cluster (`tests/kind`).

**Next action (proposed order, not yet confirmed by Tom; see "Status assessment"):** 1. automated tests
(done: render, local routing and kind end-to-end tests, see `tests/`); 2. fix the
chart bugs found by the first cluster run and tenant spoofing (done, see session
history); 3. resource hardening (done, see session history); 4. per-tenant
isolation: container logs wait on disk while a backend is down (done, see session
history), and tenants of a destination have separate queues (done); metrics and pushed
data wait on disk, too, in a temporary volume (done). The chart is published since
2026-12-29, first version 0.1.0 (see "Releasing" in `AGENTS.md`). Later, optional step 2 of the tenant
model: a controller as dynamic source of `tenantDestinations`.

**Gaps found by the controller-design comparison (see session history):**
Tenant-written monitors are not supported (low priority, Tom 2026-12-29).

Agent instructions and working agreements: `AGENTS.md` (repository root).
Read this document first when resuming. Update the status, decisions, unresolved
questions, and next action at each meaningful milestone and before a break.
Record completed work with file paths and actual validation outcomes. Do not
record credentials or raw tenant telemetry here. This repository is public:
do not record names, identifiers, endpoints or code of any company-internal
setup; describe reference designs generically.

## Local validation recipe

Used for all validation so far (no Docker or cluster needed); work in a
temporary directory and delete it afterwards.

1. `helm lint charts/hostel` and
   `helm template t charts/hostel -f <values>`; extract
   `spec.config` of each `OpenTelemetryCollector` (`t-daemon`, `t-logs`).
2. Download `otelcol-contrib_0.167.0_<os>_<arch>.tar.gz` (version matching
   `defaultCRConfig.image`) from
   `open-telemetry/opentelemetry-collector-releases`.
3. Replace `/var/run/secrets/kubernetes.io/serviceaccount` with a directory
   containing stub `token` and `ca.crt`, and `/var/lib/otelcol` with a local
   directory; set env `OTEL_K8S_NODE_NAME`, `OTEL_K8S_NODE_IP`,
   `K8S_NODE_NAME`; run `otelcol-contrib validate --config=file:<config>`.
4. End to end: additionally remove `k8s_attributes`, the `k8s_api` detector,
   `k8s_objects` and leader elector extensions (they need an API server);
   point `file_log` at fake `<dir>/<ns>_<pod>_<uid>/<container>/0.log` files
   (`<RFC3339 time> stdout F <message>`) with `start_at: beginning`; set
   `encoding: json` on `otlp_http` exporters and capture requests with a small
   Python HTTP server (gzip-decode the body; check `X-Scope-OrgID`); send
   OTLP with `curl` to the daemon. For Kafka, run an in-process broker with
   franz-go `kfake` (`AllowAutoTopicCreation`) and consume all topics.
5. Use async shells for long-running processes and stop them by shell id;
   `kill` needs numeric PIDs. Header templates contain braces, so use values
   files, not `--set`.

## Guiding principle

Treat this as a fresh, standalone open source project. Base design decisions
on current best practices and upstream evidence, not on existing internal
setups or how things were done before.

## Chart identity and upstream sync

The project and chart are named `hostel` (final name, decided 2026-12-28;
previously `multi-tenant-telemetry` / `multi-tenant-kube-stack`). The chart in
`charts/hostel` is a fork of upstream `opentelemetry-kube-stack` with its own
version starting at `0.1.0`, so it is not mistaken for, or replaced by, the
upstream chart. The upstream base is recorded in the `Chart.yaml` annotations.

- Branch `upstream` holds the pristine upstream chart at the same path;
  `main` merges it. `git diff upstream main` shows the complete fork delta.
- Update with `hack/sync-upstream.sh <version>` from a clean `main`. It commits
  the release to `upstream`, merges, rebuilds `Chart.yaml` (upstream content
  plus fork name, version, description, maintainers, and annotations), and stops only on
  other conflicts.
- Rules that keep merges cheap:
  - Put fork logic in `templates/_multitenant.tpl`; upstream files carry only
    call sites (currently 4 lines in `_config.tpl`, 1 line each in
    `collector.yaml` and `_helpers.tpl`).
  - Keep the internal `opentelemetry-kube-stack.*` template names.
  - Never edit files on `upstream` by hand.
  - The chart `README.md` is the fork's own, generated by helm-docs from
    `README.md.gotmpl` and the `values.yaml` `# --` comments (decided
    2026-12-28: upstream's README described a different product). The sync
    script restores it after merging and regenerates it when helm-docs is
    installed. `Chart.yaml` `home` and `sources` are also fork-owned.
- After every sync, re-run the platform metrics render checks (see session
  history) and the tests in `tests/`, and review the golden file diff.

## Goal and scope

Adapt `charts/hostel` to provide a usable default pipeline:

```text
Kubernetes container logs and metric sources
  -> collection / scraping
  -> Kubernetes enrichment and trusted tenant attribution
  -> processing and tenant-aware routing
  -> the configured logs / metrics backend for that tenant
```

Collection, processing, and export must work together, not merely expose
independent configuration examples. Backend addresses and secret references
will still need deployment-specific configuration.

Initial scope is logs and metrics. Changes to traces, dashboards, alerting,
backend provisioning, or tenant provisioning require an explicit scope decision.
The upstream chart already has a traces pipeline; preserve its behavior unless
we agree otherwise.

## Confirmed direction

- Start from the chart already added to this repository.
- Support multi-tenant Kubernetes logging and monitoring end to end.
- Route telemetry to the correct backend destination for its tenant.
- Identify tenant namespaces using a configurable namespace-name rule that
  supports both literal prefixes and regular expressions.
- Maintain persistent documentation so work can resume without reconstructing
  prior decisions.

## Tenant namespace selection requirement

Confirmed on 2026-12-27: expose a setting that distinguishes tenant namespaces
from other namespaces by their names.

- A literal prefix of `hello-` matches `hello-app` and `hello-team-prod`, but not
  `other-hello-app` or `kube-system`.
- A regular expression supports more specific naming conventions, such as
  `^hello-[0-9]{4}$` matching `hello-1234` but not `hello-team` or
  `hello-1234-extra`.

This rule classifies namespaces as tenant namespaces; it does not by itself
define tenant IDs, establish authorization, choose a destination, or require
dropping non-matching telemetry. Those policies still need agreement.

The chart values interface is `tenantNamespaceSelector.matchType` (`prefix` or
`regex`) and `tenantNamespaceSelector.pattern`. An empty pattern disables
selection, meaning no namespace is a tenant namespace.

Implemented semantics (helper `opentelemetry-kube-stack.tenantNamespaceRegex`
in `templates/_multitenant.tpl`):

- `prefix`: the value is regex-quoted and anchored at the start (`^hello-`).
- `regex`: RE2 syntax, wrapped as `^(?:<pattern>)$`, so it must match the
  whole namespace name. Invalid regexes and unknown `matchType` values fail
  the render. Patterns containing `{{` are rejected because the collector
  config is passed through `tpl`.
- Set regexes containing backslashes through a values file. `helm --set`
  strips backslashes.

## Platform metrics path

Note: component and exporter names below predate the logs path; current names
are listed in "Logs path".

Decided on 2026-12-27: metrics that do not belong to tenant namespaces go to a
single static platform endpoint. Rejected putting this into `defaultCRConfig`:
it is merged into every collector (duplicate export), its pipeline lists are
replaced, not merged, by collector configs (the daemon's `metrics` pipeline
would silently drop it), and it would not exclude tenant data.

Implemented:

- `platformExporters` (top level list; empty disables): each entry has `name`
  and `type` (required), optional `endpoint`, and `config` for extra exporter
  settings (TLS, headers, queue). Each entry renders as exporter
  `<type>/platform-<name>`; all are attached to the single `metrics/platform`
  pipeline (fan-out). Duplicate `<type>/<name>` combinations fail the render.
- Fail closed: a non-empty `platformExporters` with an empty
  `tenantNamespaceSelector.pattern` fails the render, because the platform
  pipeline would otherwise export tenant metrics unfiltered.
- `presets.platformMetrics.enabled`: `false` in `defaultCRConfig`, `true` on
  `collectors.daemon`.
- When enabled and `platformExporters` is non-empty, the chart adds a `metrics/platform`
  pipeline. It reuses the `metrics` pipeline's receivers and processors, inserts
  `filter/platform` before `batch` (after `k8s_attributes`), and exports to
  `<type>/platform`. `resource/global` is appended as on all pipelines.
- `filter/platform` drops data points where either resource
  `k8s.namespace.name` or data point attribute `namespace` (Prometheus/cAdvisor
  labels) matches the tenant regex. Data without a namespace (node, host,
  cluster-scoped) stays on the platform path.

Known gaps / risks to revisit:

- OTLP senders can set `k8s.namespace.name` themselves. Confirmed and fixed on
  2026-12-28 (see "Take the tenant of pushed data from the connection").
- Only the `namespace` data point label is checked. Sources using other labels,
  e.g. `exported_namespace` from kube-state-metrics with `honor_labels`, are
  not yet covered.
- Kube-state-metrics / cluster-level scrape ownership (daemon vs. a cluster
  collector with target allocator) is not settled.
- No `README.md.gotmpl`/helm-docs setup exists in this chart copy; the
  generated chart README was not regenerated.

## Initial chart observations

These are source observations, not evidence of a working deployment.

| Area | Observed baseline | Source |
| --- | --- | --- |
| Versions | Chart `0.29.1`, app version `0.162.0`; operator dependency `0.128.0` | `charts/hostel/Chart.yaml` |
| Collection | Enabled daemonset collector; log, kubelet, host, Kubernetes attributes, events, and cluster metric presets enabled | `charts/hostel/values.yaml`, `collectors.daemon` |
| Scraping | Default daemon scrape file; presets are an alternative and cannot be enabled alongside a non-empty scrape file | `charts/hostel/values.yaml`, chart README |
| Export | Default logs, metrics, and traces pipelines reference the `debug` exporter, not tenant backend destinations | `charts/hostel/values.yaml`, `collectors.daemon.config` |
| Configuration | Collector CRs merge configuration and apply presets during rendering | `charts/hostel/templates/collector.yaml`, `templates/_config.tpl` |
| Documentation | Chart README is generated; chart prose belongs in `README.md.gotmpl`, value descriptions in `values.yaml` | `charts/hostel/README.md` |

The defaults reviewed do not establish a tenant identity contract or tenant
backend routing. Generated configurations and the exact Collector image's
component support still need to be verified.

## Open decisions

| Decision | What must be established |
| --- | --- |
| Namespace selector | Applied to platform and tenant metrics and logs. Duplicate group names fail the render. Near-miss names: `tenantNamespaceSelector.nearMiss` (warn or drop) |
| Tenant identity | Namespace ownership model; authoritative mapping; protected metadata; handling of spoofed identity in application telemetry |
| Destinations | Decided for metrics and logs: tenant headers, endpoints per `tenantDestinations` with per-signal exporters. Platform path not routable by dimensions yet |
| Unknown identity | Policy for absent, invalid, deleted, or unmapped tenant metadata; no accidental fallback into another tenant |
| Shared telemetry | Ownership of node, control-plane, collector, and other cluster-wide telemetry; treatment of mixed-tenant metric batches and samples |
| Topology | Shared agents with routing, gateway collectors, or dedicated collectors; required isolation strength and trust boundaries |
| Processing | Log parsing, enrichment, filtering/redaction, metric labels, cardinality limits, and processor ordering |
| Reliability | Retry and queue limits, persistence needs, overload behavior, and protection against one tenant affecting others |
| Deployment | Supported Kubernetes/Helm versions, Collector distribution/version, CRD/operator ownership, TLS, secrets, and RBAC/network constraints |

## Infrastructure metrics sources (findings 2026-12-27)

- **node-exporter**: `nodeExporter.enabled: false` by default. The daemon's
  `daemon_scrape_configs.yaml` always scrapes `${OTEL_K8S_NODE_IP}:9100`, so
  without node-exporter that job just fails. Series carry no namespace, so
  they go to the platform exporters. Enabling node-exporter also renders a
  ServiceMonitor; with a target allocator this would double-scrape. Overlaps
  with the enabled `hostMetrics` preset (same node data, OTel naming).
- **kube-state-metrics**: `kubeStateMetrics.enabled: false` by default. When
  enabled, it is only exposed through a ServiceMonitor (`honorLabels: true`);
  no collector has a target allocator, so nothing would scrape it. Overlaps
  with the enabled `clusterMetrics` preset (`k8s_cluster` receiver).
- **Filter impact**: KSM series keep the object's `namespace` label, cAdvisor
  series carry `namespace`, and `k8s_cluster` metrics carry
  `k8s.namespace.name`. The platform filter therefore drops all
  infrastructure metrics about tenant namespaces (pod restarts, quotas,
  container CPU/memory). Cluster-scoped series (nodes) still go to platform.
- **Decided (Tom, 2026-12-27)**: keep dropping everything with a tenant
  namespace from the platform backend, including infrastructure metrics about
  tenant workloads (KSM, cAdvisor, kubelet, cluster metrics). Platform
  visibility into tenant pod health and capacity must therefore come from
  the tenant backends or a later explicit exception.
- **Decided and implemented (Tom, 2026-12-27)**: Prometheus-native infrastructure sources (kube-state-metrics,
  node-exporter, kubelet/cAdvisor) collected by the OTel Collector; disable
  `clusterMetrics`, `hostMetrics`, `kubeletMetrics`. Evidence from local
  contrib checkout (2026-12-14): `kubeletstats`/`hostmetrics` names are being
  migrated to new semantic conventions behind alpha feature gates added in
  v0.166.0 (issue 50728), so OTel-native names will change; KSM and
  node-exporter names are stable with mature alert/dashboard sets. The routing
  connector supports `datapoint` context, so per-tenant routing works with
  Prometheus-style per-series namespaces. Revisit OTel-native once the K8s
  semantic conventions are stable.
- Superseded findings above describe the upstream defaults before this change.

## Tenant metrics routing: runtime dynamics (analysis 2026-12-27)

Requirement (Tom): adding or deleting a tenant namespace must take effect at
runtime, without manual reconfiguration.

Evidence (local checkouts, collector-contrib main 2026-12-14):

- Collector config changes always rebuild the whole service: on reload the
  collector shuts down all components and recreates them
  (`otelcol/collector.go` `reloadConfiguration`). Operator-managed config
  changes roll the pods. Either way, every tenant change interrupts all
  tenants on all nodes and drops in-memory queues.
- `processor/partitioning` (alpha, contrib distribution since v0.164.0, not in
  the `k8s` distribution) splits batches by an OTTL expression (including
  `datapoint` context) into request metadata. With exporter
  `sending_queue::batch::partition::metadata_keys` and the `headers_setter`
  extension (`from_context`), a single exporter sends each tenant's data with
  its own tenant header (e.g. `X-Scope-OrgID`).

Options:

1. **Per-tenant exporters in the agents, config regenerated on namespace
   change.** Rejected: every change restarts all agents, N exporters and
   queues per node, does not scale.
2. **One exporter, tenant as data (recommended default).** Agents attribute a
   tenant ID from the namespace (name or namespace label via
   `k8s_attributes`, both picked up at runtime), partition by it, and send to
   a multi-tenant backend with a per-tenant header. Tenant add/delete needs no
   config change. Requires a backend with header-based tenancy (Mimir,
   Cortex, Thanos Receive, Loki, VictoriaMetrics via vmauth) and collector
   >= 0.164 contrib (or a custom build).
3. **Distinct per-tenant destinations (different endpoints/credentials).**
   Agents stay static (option 2 style, sending to an internal gateway); a
   gateway tier holds the per-tenant exporters, its config generated from a
   tenant source (controller or GitOps). Tenant changes only roll the
   gateway; persistent queues (`file_storage`) avoid loss.

**Decided (Tom, 2026-12-27): option 2.** One shared multi-tenant backend,
tenant carried as a header; no per-tenant exporters.

Implemented design (2026-12-27, Tom prefers the contrib image over a custom
build):

- Tenant ID derived from `tenantNamespaceSelector`: in `regex` mode a named
  capture group `tenant` becomes the tenant ID (e.g.
  `hello-(?P<tenant>[0-9]{4})(-.+)?` maps `hello-1234-dev` and
  `hello-1234-prd` to `1234`); without that group, and in `prefix` mode, the
  full namespace name is the tenant ID. Implemented with OTTL
  `ExtractPatterns(...)["tenant"]` (converter indexing is supported).
- Namespace source precedence: Kubernetes-attributed resource namespace
  (`k8s.namespace.name`) if it is a tenant namespace, otherwise the
  data point `namespace` label (KSM, cAdvisor, kubelet). A tenant workload
  cannot route into another tenant through data point labels.
- Header name configurable, default `X-Scope-OrgID`.
- Image: `otel/opentelemetry-collector-contrib:0.167.0` (latest release) for
  the chart's collectors. The operator (0.162.0) keeps its own default image;
  running a newer collector than the operator is expected to work but must be
  verified in a cluster.

## Generic tenant model (decided 2026-12-27)

Requirement (Tom): describe the tenant namespace structure generically, e.g.
`t00010-tom-acc-eu1` where `t00010` drives headers and `acc`/`eu1` drive the
endpoint, for any user's setup.

Decision, in two steps:

1. **Now (implemented):** named regex groups of `tenantNamespaceSelector`
   are variables, together with `{namespace}` and `{tenant}`.
   `tenantHeaders` maps header names to templates over variables (dynamic at
   runtime, no restarts for new tenants). `tenantDestinations` is a small,
   static, ordered list matching variable values to exporters (first match
   wins); unmatched tenant data is dropped and counted. Endpoints cannot be
   chosen from data inside the Collector, so destinations are enumerated;
   they scale with environments x datacenters, not with tenants.
2. **Later, optional:** a controller that discovers namespaces and generates
   the same `tenantDestinations` dynamically (e.g. from endpoint templates
   with allowlists), only if endpoints must change at runtime. Compare
   delivery options first (controller-owned `OpenTelemetryCollector` CR,
   OpAMP, HTTP confmap sources). A gateway tier with >= 2 replicas, PDB and
   persistent queues is required; restarts must be tested under load. Not
   started; scope as a separate component with its own release process.

Context: a common alternative is a controller that serves HTTP config
fragments and restarts a gateway on change; the design above avoids those
restarts.

## Logs path (decided 2026-12-27)

Sources:

- Container log files: `/var/log/pods/<ns>_<pod>_<uid>/<container>/<n>.log`
  via `filelog` with the `container` parser; namespace, pod and container come
  from the kubelet-controlled path, so they cannot be spoofed by workloads.
- Kubernetes events: `k8s_objects` (watch `events.k8s.io`) on the daemon with
  leader election; the receiver sets resource `k8s.namespace.name` to the
  object namespace (`receiver/k8sobjectsreceiver/unstructured_to_logdata.go`).
- OTLP logs pushed to the daemon; namespace from `k8s_attributes` (see open
  risk on OTLP attribution).

Topology (decided): a dedicated `collectors.logs` daemonset reads the log
files; `collectors.daemon` keeps metrics, OTLP (all signals, one endpoint for
apps) and events. Reasons: log bursts cannot exhaust the memory of the metrics
collector; only the logs collector runs as root (needed to read
`/var/log/pods` and to store read offsets with `storeCheckpoints`); separate
sizing and rollout. Cost: one more pod per node, a second pod watch.
`logs` sets `includeCollectorLogs: false` (excludes its own logs only) and
`storeCheckpoints: true` (offsets in host `/var/lib/otelcol`, so logs written
during a restart are not lost).

Values (decided: per-signal lists in the existing entries; breaking, nothing
released):

- `platformExporters: {metrics: [...], logs: [...]}`.
- `tenantDestinations[].exporters: {metrics: [...], logs: [...]}`; matching is
  shared, so a destination is defined once. Tenant data matching a destination
  without exporters for its signal is dropped and counted (no fall-through).
- `tenantHeaders` is shared by all signals.
- `tenantMetadata` (added later the same day): named templates attached to every
  tenant request as client metadata (partition keys with the user's key
  names), for exporters that read metadata, e.g. Kafka
  `logs.topic_from_metadata_key: topic` with `topic: "logs-{tenant}"` (one
  topic per tenant). Header partition keys stay internal (`tenant_header_<i>`,
  prefix reserved).
- Per exporter `tenantHeaders: false`: no `auth.authenticator` is injected,
  required for exporters whose `auth` is not an extension (Kafka `auth` is
  SASL/Kerberos; the collector rejects `authenticator` there, verified).
- Presets `platformLogs` / `tenantLogs` mirror the metrics presets; enabled on
  `daemon` and `logs`.

Implementation: one hook `applyMultiTenantConfig` (replaces the two metrics
hooks in `_config.tpl`) applies `applyPlatformConfig` / `applyTenantConfig` per
signal. Logs use the `log` OTTL context and the resource namespace only (no
`namespace` label). Current names, per `<signal>` (`metrics`, `logs`):

- pipelines `<signal>/platform`, `<signal>/tenant`, `<signal>/tenant-<dest>`,
  `<signal>/tenant-unmatched`;
- processors `filter/platform-<signal>`, `transform/tenant-<signal>`,
  `filter/tenant-<signal>`, `partitioning/tenant-<signal>`,
  `transform/tenant-cleanup-<signal>`; connector `routing/tenant-<signal>`;
- exporters `<type>/platform-<signal>-<name>`,
  `<type>/tenant-<dest>-<signal>-<name>`; shared `debug/tenant-unmatched` and
  `headers_setter/tenant`.

Known gap: platform logs keep inbound `mt.*` attributes from OTLP senders (harmless, not
used for platform routing).

## Status assessment (2026-12-27)

Prototype quality: the design holds, but it is not yet recommendable to others.

Strengths: fail-closed selector checks; tenant attribution from the kubelet log
path and resource namespace (spoofing tests pass); new tenants need no config
change or restart; fork logic isolated in `_multitenant.tpl` with a scripted
upstream sync.

Weaknesses, in priority order:

1. Never run in a cluster; all validation is local.
2. No automated tests for about 450 lines of template logic that generate
   the collector config; every check was manual, so upstream syncs and
   refactors can break routing silently.
3. Resources (fixed on 2026-12-28): no `memory_limiter` or resource limits; base pipelines process
   every item a second time only for `debug`; `batch` deprecated in 0.167.
   A `memory_limiter` cannot be placed first today because the
   `kubernetesAttributes` preset always puts `k8s_attributes` first; this
   needs a fork preset that inserts `memory_limiter` first and sets resource
   limits. One `memory_limiter` config is a single shared instance per
   process (collector source), so it limits the whole process.
4. Tenant isolation: tenants routed to the same destination share one
   exporter queue, so one noisy tenant or slow backend delays the others; no
   per-tenant rate or cardinality limits (queues split on 2026-12-29).
5. Security: `k8s_attributes` does not overwrite a `k8s.namespace.name` set by
   OTLP senders (fixed on 2026-12-28); upstream collector ClusterRole
   reads Secrets; kubelet scrapes use `insecure_skip_verify` (both reviewed on
   2026-12-29, see session history).
6. Small items: duplicate named groups across regex alternatives (rejected
   since 2026-12-29); no user-facing getting-started documentation.

## Adding processors

- Per collector (main place): define under `collectors.<name>.config.processors`
  and list it in that collector's base pipeline
  (`collectors.<name>.config.service.pipelines.<signal>.processors`). The list
  replaces the default, so write it out in full. The `<signal>/platform` and
  `<signal>/tenant` pipelines copy the final list and insert their filters
  before `queue_batch` (or `batch`), so one entry covers all three. The chart then
  removes the base pipeline if it only exports to `debug`.
- The chart changes that list: the `kubernetesAttributes` preset puts
  `k8s_attributes` first, `memory_limiter` is then moved before it, and `rewriteDeprecatedComponentNames` renames old
  names (e.g. `resourcedetection/env` -> `resource_detection/env`).
- `defaultCRConfig.config.processors` makes a definition available to all
  collectors, but pipeline lists are not merged.
- Destination pipelines contain only chart processors; there is no extension
  point there yet. Exporter settings (queue, retry) go in the exporter
  `config`.

## Proposed engineering guardrails

These are design criteria to confirm, not implemented guarantees.

- Derive tenant identity from platform-controlled metadata, not an untrusted
  application-supplied attribute or header.
- Establish identity before routing; separate tenant data before any operation
  that could mix it into an export request.
- Do not equate a routing rule with a hard security boundary. Document collector
  privileges and enforce backend authentication and authorization.
- Make missing identity, route failures, dropped data, and queue saturation
  visible without exposing sensitive payloads.
- Treat cluster-wide metrics separately from namespaced workload telemetry.
  Metrics may need sample-level attribution rather than resource-only routing.
- Reference Kubernetes Secrets for credentials; do not embed them in values or
  documentation.
- Reuse chart configuration and helpers where possible and keep the upstream
  delta small.

## Delivery sequence

| Phase | Status | Completion evidence |
| --- | --- | --- |
| Record starting point | Complete | This work log and root README link |
| Agree tenant/backend contract | Metrics and logs done | Concrete mapping, backend interface, unknown-tenant policy, shared-telemetry policy |
| Trace current rendered pipelines | Metrics and logs done | Logs/metrics source inventory, metadata propagation, processor order, component availability, scrape ownership |
| Design minimal chart changes | Metrics and logs done | Agreed values interface, routing topology, isolation boundaries, upgrade compatibility |
| Implement configuration | Metrics, logs and resource hardening done | Collection, enrichment, routing, export, secret references, and related documentation |
| Validate behavior | Local render, `otelcol validate` and end-to-end done; real cluster pending | Render checks, Collector config validation, and end-to-end isolation/failure checks |
| Document deployment and operations | Pending | Installation example, troubleshooting, onboarding/offboarding, and final resume state |

## Acceptance evidence to collect

- Namespace selection distinguishes prefix matches from names containing the
  prefix elsewhere and supports strict regex patterns; invalid expressions and
  an unset selector follow the agreed configuration policy.
- Logs and workload metrics from two tenants arrive only at their respective
  configured destinations, including when both tenants share a node.
- Untrusted tenant attributes cannot override the authoritative mapping.
- Mixed-tenant metrics are correctly separated, including cAdvisor and other
  sources whose namespace identity resides on individual data points.
- Missing and invalid tenant mappings follow the agreed policy and are visible.
- Shared infrastructure telemetry follows its explicit ownership policy.
- Scrape ownership avoids duplicate collection across agents and target
  allocation; logs avoid collector self-ingestion loops.
- Backend outage and recovery demonstrate bounded queues, retries, documented
  loss behavior, and the agreed cross-tenant impact limits.
- Valid example values render and pass the actual Collector version's config
  validation; invalid routing inputs fail with actionable errors.

## Session history

### 2026-12-26 - Starting point

- Reviewed root README, chart metadata, daemon collector defaults, and the
  collector rendering entry points.
- Added this work log and linked it from the root README.
- No chart configuration, templates, or dependencies changed.
- No rendering, runtime, or end-to-end validation performed; this session is
  documentation-only.
- Resume with the tenant identity contract, then backend requirements.

### 2026-12-27 - Namespace selector values

- Added `tenantNamespaceSelector` to
  `charts/hostel/values.yaml` with `matchType` (`prefix` or
  `regex`) and an empty-by-default `pattern`.
- Distinguished namespace classification from tenant identity and routing.
- The empty pattern disables selection; the chart does not consume this value
  yet.
- `helm lint` passed; `helm template` rendered with `matchType=regex` and a
  regex pattern. The current templates do not yet consume the selector, so
  this confirms values are accepted, not matching behavior.
- Resume by implementing template/collector handling, regex validation, and
  matching semantics.

### 2026-12-27 - Platform metrics path

- Challenged and rejected the `defaultCRConfig` approach (see "Platform metrics
  path"); implemented `platformExporter`, `presets.platformMetrics`, and the
  selector helper instead.
- Changed: `charts/hostel/values.yaml`, `values.schema.json`,
  `templates/collector.yaml` (passes `tenantNamespaceSelector` and
  `platformExporter` to the config context), `templates/_config.tpl`.
- Validation:
  - `helm lint` passed. Default render (empty endpoint) adds no platform
    components.
  - Prefix and regex renders produce the expected pipeline and filter. Invalid
    regex, unknown `matchType`, and a missing metrics pipeline fail with clear
    errors.
  - `otelcol-contrib` 0.162.0 `validate` parsed the full rendered config. The
    pipeline build then stopped on local-only prerequisites (no service-account
    token, Linux-only `host_metrics`, no Kubernetes API), not on the new
    components.
  - End to end on the same binary with the rendered `filter/platform` and regex
    `hello-\d{4}`: dropped resource `hello-1234` and the `hello-1234` data point
    inside a mixed cAdvisor-style metric; kept `hello-team`, `x-hello-1234`,
    `kube-system`, and metrics without a namespace.
- Not validated in a real cluster yet.
- Follow-up review fix: an endpoint without a tenant selector previously
  produced an unfiltered `metrics/platform` pipeline. The render now fails in
  that case. Verified with `helm lint` and renders: default (no endpoint) adds
  nothing; endpoint without selector fails with an actionable error; endpoint
  with prefix adds `filter/platform`; preset disabled adds nothing.
- Resume with the tenant metrics routing design (see "Resume here").

### 2026-12-27 - Multiple platform exporters

- Replaced the single `platformExporter` object with the `platformExporters`
  list (values, schema, `templates/collector.yaml`, `templates/_config.tpl`).
  No compatibility alias: the chart is unreleased.
- Fan-out design: one shared filtered pipeline, multiple exporters. Caveat: in
  a single pipeline a slow or failing exporter can apply back-pressure to the
  others once its queue fills; enable `sending_queue` per exporter via
  `config` if backends have different reliability.
- Verified with `helm lint` and renders: empty list adds nothing; two
  exporters (otlp + prometheusremotewrite) render with correct names and
  config and are both attached to `metrics/platform`; missing selector,
  duplicate names, and missing `name` fail with actionable errors.

### 2026-12-27 - Chart rename and upstream sync

- Verified the original import (`6980a56`) is byte-identical to upstream
  `opentelemetry-kube-stack` 0.29.1 from `helm pull`.
- Created branch `upstream` from it: dropped the redundant packaged `.tgz` and
  moved the chart to `charts/multi-tenant-kube-stack` (pure rename), then
  merged into `main`.
- Renamed the chart to `multi-tenant-kube-stack`, version `0.1.0`, new
  description, upstream annotations. Moved fork templates from `_config.tpl`
  to `templates/_multitenant.tpl`.
- Render with platform values is identical before and after the rename once
  chart name/version strings are normalized; `helm lint` passes.
- Added `hack/sync-upstream.sh`. Tested in throwaway clones (0.29.1 is the
  latest upstream release, so 0.29.0 was used to force real changes):
  no-op sync exits cleanly; a sync with changes merges, rebuilds `Chart.yaml`,
  lints, commits, and the platform pipeline still renders; a deliberate
  conflicting fork edit stops the script with only `values.yaml` listed.
- Commits: `ab48df3` (multi-tenant work), `3021a8c` (relocation merge),
  `c1fdc36` (rename and sync script), plus the follow-up script fixes.
- Not pushed; the `upstream` branch exists only locally until pushed.
- Maintainer set to Tom. The sync script now also preserves `maintainers`;
  verified that a no-op sync reproduces `Chart.yaml` exactly and a 0.29.0 sync
  changes only the `upstream-version` annotation.

### 2026-12-27 - Prometheus-native infrastructure metrics

- Daemon collector now uses `presets.prometheus.*` instead of
  `daemon_scrape_configs.yaml` (`scrape_configs_file: ""`): `nodeExporter`,
  `cadvisor`, `podAnnotations` (upstream presets) plus two fork presets in
  `templates/_multitenant.tpl`:
  - `kubelet`: kubelet `/metrics` (e.g. `kubelet_volume_stats_*`, replacing
    what `kubeletMetrics` provided); adds `metrics_path="/metrics"` so its `up`
    series does not collide with the cAdvisor job (same job and instance).
  - `kubeStateMetrics`: pod discovery restricted to the KSM namespace, the
    local node, and the chart's KSM labels, so it is scraped exactly once
    without a target allocator and tenant pods cannot impersonate it.
    `honor_labels: true` keeps KSM's object `namespace` label.
- Disabled `kubeletMetrics`, `hostMetrics`, `clusterMetrics` on the daemon.
- `kubeStateMetrics.enabled` and `nodeExporter.enabled` default to `true`;
  their ServiceMonitors are disabled. KSM `collectors` exclude secrets,
  configmaps, leases, CSRs and webhook configurations, so KSM has no Secret
  RBAC. Note: this list replaces the subchart default and must be reviewed when
  the KSM subchart is upgraded.
- Using an existing cluster KSM/node-exporter: disable the subchart and set
  `presets.prometheus.kubeStateMetrics.namespace` / `labelSelector` (and
  `nodeExporter.port` if needed).
- Hook points in upstream files: one call in `_config.tpl`, the
  `kubeStateMetricsNamespace` argument in `collector.yaml`, preset defaults in
  `values.yaml`, and two schema entries.
- Validation:
  - `helm lint` passes; default render has KSM and node-exporter without
    ServiceMonitors and without `k8s_cluster`, `hostmetrics`, `kubeletstats`.
  - `metrics/platform` includes all five Prometheus receivers.
  - `otelcol-contrib` 0.162.0 `validate`: full config parses; with only the
    Kubernetes-API-dependent upstream components removed (`k8s_api` detector,
    `k8s_attributes`, `k8s_objects`, leader elector) the pipelines build.
  - Functional run on 0.162.0: fake KSM output scraped with
    `honor_labels: true` through the rendered `filter/platform`: `hello-team`
    series dropped, `kube-system` series kept with KSM's own namespace even
    when the target carried a conflicting `namespace` label, node series kept.
  - Non-daemonset collector with the new presets fails with a clear error;
    disabling both subcharts renders.
- Known gaps (not addressed):
  - Upstream `cadvisor` preset has no `metrics_path` label, so
    kubernetes-mixin cAdvisor queries (`metrics_path="/metrics/cadvisor"`)
    need adjusting or a fork change.
  - Kubelet scrapes use `insecure_skip_verify: true` (upstream pattern).
  - The upstream collector ClusterRole grants read on Secrets; review for
    least privilege.
- Not validated in a real cluster.

### 2026-12-27 - Tenant metrics path (header-based, runtime dynamic)

- New values: `tenantExporters` (list like `platformExporters`, entries become
  `<type>/tenant-<name>`), `tenantHeader` (default `X-Scope-OrgID`),
  `presets.tenantMetrics.enabled` (true on the daemon). Tenant ID rule
  documented on `tenantNamespaceSelector`.
- `metrics/tenant` pipeline (`templates/_multitenant.tpl`): same receivers and
  processors as `metrics`, plus before `batch`: `transform/tenant` (drops
  inbound `tenant.id`, derives it from the data point `namespace`, then from
  the resource `k8s.namespace.name`, which wins) and `filter/tenant` (drops
  non-tenant data points); after `batch`: `partitioning/tenant` (one request
  per tenant, `tenant_id` in request metadata) and `transform/tenant_cleanup`
  (removes `tenant.id`). Exporters get `auth: headers_setter/tenant`; if they
  batch in `sending_queue`, `partition.metadata_keys: [tenant_id]` is added.
- Render fails for: no tenant selector, `config.auth` (conflicts with the
  header extension), `config.wal` (remote-write WAL loses request metadata).
- Exporter list handling shared with the platform path
  (`collector.addExporters`); platform render unchanged.
- Collector image `otel/opentelemetry-collector-contrib:0.167.0`. In 0.167
  `prometheusremotewrite` is named `prometheus_remote_write` (old name still
  accepted as an alias).
- Validation (otelcol-contrib 0.167.0, local):
  - `helm lint`; full rendered config passes `validate`.
  - End to end with rendered processors, fake KSM (honor_labels) and OTLP
    input, capture backend recording headers: tenant `1234` received
    `hello-1234-dev` and `hello-1234-prd`; `5678` received `hello-5678` and
    a `hello-5678-prd` workload labelling data `namespace=hello-1234-dev`
    (resource wins); a `kube-system` data point with spoofed `tenant.id=1234`
    went to platform only; `tenant.id` never reached tenant backends; every
    request held one tenant with the matching header for both `otlp_http` and
    `prometheus_remote_write`; platform got only `kube-system`, `hello-team`
    (not matching the regex) and node series; no collector errors.
  - Prefix mode uses the full namespace name; the three failure cases fail
    with clear errors; default render changes only the collector image.
- Runtime dynamics: tenants are data, so adding or deleting tenant namespaces
  needs no config change and no restart.
- Open points:
  - OTLP-pushed data: resource `k8s.namespace.name` comes from
    `k8s_attributes` pod association, which a workload can influence via its
    own resource attributes (e.g. `k8s.pod.uid`). Harden association
    (connection-based) before trusting OTLP pushes for tenant routing.
  - Many tenants per node means many small requests; consider exporter
    `sending_queue.batch` (partitioned automatically).
  - Unknown tenants: handled by the backend (e.g. Mimir accepts any tenant ID
    by default); decide whether the backend should restrict tenant IDs.
  - Operator 0.162 managing collector 0.167 not verified in a cluster.

### 2026-12-27 - Generic tenant model, step 1

- Replaced `tenantExporters`/`tenantHeader` (unreleased, no alias) with
  `tenantHeaders` (header -> template, default `X-Scope-OrgID: "{tenant}"`)
  and `tenantDestinations` (`name`, `match`, `exporters`).
- Pipelines: `metrics/tenant` (adds `mt.ns`, `mt.tenant`, `mt.g.<group>`
  data point attributes; resource namespace wins; inbound `mt.*` removed;
  filters non-tenant; batches) -> `routing/tenant` connector (datapoint
  context, first match, `error_mode: ignore`) -> `metrics/tenant-<name>`
  (`partitioning/tenant` with one key per header, `transform/tenant_cleanup`,
  exporters `<type>/tenant-<name>-<exporter>` with `headers_setter/tenant`)
  or `metrics/tenant-unmatched` (`debug/tenant-unmatched`, sampled). Header
  templates compile to OTTL `Concat`. Exporter `sending_queue.batch` is
  partitioned by all header keys. Without `tenantHeaders`, no header
  extension or partitioning is added.
- Render fails for: unknown variables in headers or `match`, header templates
  without variables, reserved group name `namespace`, duplicate or invalid
  destination names, empty exporter lists, `auth`/`wal` with headers.
- Validation (otelcol-contrib 0.167.0, local): `helm lint`; full rendered
  config passes `validate`; default render identical to the previous commit.
  End to end with pattern
  `(?P<tenant>t[0-9]{5})-.+-(?P<env>[a-z]+)-(?P<dc>[a-z]+)`, headers
  `X-Scope-OrgID: "{tenant}"` and `X-Env-Dc: "{env}/{dc}"`, destinations
  `acc-eu1` (`env: acc, dc: eu1`) and `prd` (`env: [prd, prod]`):
  `t00010-tom-acc-eu1`, `t00010-x-acc-eu1` -> acc-eu1 with `t00010`;
  `t00020-a-acc-eu1` -> acc-eu1 with `t00020` in separate requests;
  `t00010-tom-prd-eu2` -> prd with `prd/eu2`; a `t00020-b-prd-eu1` workload
  labelling `namespace=t00010-tom-acc-eu1` with spoofed `mt.*` -> prd as
  `t00020`; `t00030-a-tst-eu1` -> unmatched debug exporter only;
  `kube-system` and node series -> platform only; no `mt.*` attributes
  exported; no request mixed tenants; no collector errors.
- Notes: header templates contain braces, so set them in values files (Helm
  `--set` parses `{x}` as a list). Namespaces that do not fully match the
  selector are not tenant namespaces and go to the platform backend; keep
  the selector broad and use destinations plus the unmatched counter to
  catch unknown environments.

### 2026-12-27 - Commented naming-convention example

- Added a commented example to `values.yaml` for `idxxx-NAME-ENVIRONMENT-DATACENTER`
  (e.g. `id001-myns-dev-dc1`): selector with groups `tenant`, `env`, `dc` and one
  destination per env/datacenter pair. Verified by uncommenting it: `helm lint`
  passes and the render shows the four routes and endpoints.
- Open gap found: a regex that reuses a group name across alternatives
  (several naming conventions) compiles, but OTTL `ExtractPatterns` lets the
  last group of that name win, even when empty. The chart does not reject this
  yet; decide between failing on duplicate names or supporting them.
  (Rejected since 2026-12-29: `tenantNamespaceRegex` fails the render, covered by
  `tests/test_render.py`; render and routing tests pass.)

### 2026-12-27 - Logs path

- Decisions (Tom): dedicated `logs` daemonset for container log files;
  per-signal exporter lists in `platformExporters` and
  `tenantDestinations[].exporters`.
- Files: `templates/_multitenant.tpl` (signal-generic platform/tenant logic,
  `applyMultiTenantConfig`, `insertBeforeBatch`), `templates/_config.tpl`
  (single hook), `values.yaml` (values, presets, `collectors.logs`, daemon
  `logsCollection` off), `values.schema.json`.
- Validation: `helm lint` passes; rendered `daemon` and `logs` configs pass
  `otelcol-contrib 0.167.0 validate`. End to end with the 0.167.0 binary and a
  capture server (JSON encoding), selector
  `(?P<tenant>id[0-9]{3})-.+-(?P<env>dev|prod)-(?P<dc>dc1|dc2)`:
  - log files: `id001-my-ns-dev-dc1` -> dev-dc1 logs exporter with
    `X-Scope-OrgID: id001`, `mt.*` removed; `kube-system` and near miss
    `id004-x` -> platform; `id002-x-prod-dc1` (destination without log
    exporters) and `id003-x-dev-dc2` (no destination) -> dropped, counted 2.
  - checkpoints: line appended while stopped delivered once after restart, no
    duplicates.
  - OTLP logs on daemon: tenant log with spoofed `mt.tenant=id999`,
    `mt.g.env=prod` -> still `id001` dev-dc1; platform log -> platform.
  - metrics regression after renaming: resource namespace beats the
    `namespace` label; label-only data point routed to its tenant; platform ok.
  - render errors: old list formats (schema), empty exporters, unknown signal,
    `auth` on a log exporter, platform logs without selector.
- Not tested: Kubernetes events and `k8s_attributes` (need an API server),
  file permissions in a real node.

### 2026-12-27 - Exporter-agnostic tenant metadata (Kafka topic per tenant)

- Question (Tom): does the design work for non-Loki backends, e.g. Kafka with
  a topic per tenant? Finding: routing is exporter-agnostic, but the chart
  injected `auth.authenticator` into every tenant exporter (invalid for Kafka)
  and tenant metadata only existed as internal header keys.
- Implemented `tenantMetadata` and per-exporter `tenantHeaders: false`
  (`_multitenant.tpl`, `collector.yaml` merged context, `values.yaml`,
  `values.schema.json`).
- Validation: `helm lint`; rendered configs pass `otelcol-contrib 0.167.0
  validate`. End to end with the 0.167.0 binary, an in-process Kafka broker
  (franz-go `kfake`) and an HTTP capture server: topics `logs-id001` (2 lines)
  and `logs-id002` (1 line) received exactly their tenant's logs; the HTTP
  exporter in the same destination got per-tenant requests with
  `X-Scope-OrgID` and no `topic` header; the prod namespace without
  destination reached neither. Render errors: Kafka with SASL `auth` and no
  opt-out (message suggests `tenantHeaders: false`), reserved
  `tenant_header_` prefix, unknown variable, invalid key (schema).
- Not covered: topic creation and ACLs are the Kafka operator's job; a WAL
  would also drop the metadata (only checked for header users).

### 2026-12-27 - Comparison with a controller-based design

Question (Tom): could this chart be configured to do functionally the same as
a typical controller-based multi-tenant metrics setup (monitoring only)?
Reference design: a deployment collector scraping cluster sources
(apiserver, an existing kube-state-metrics and node-exporter, cAdvisor,
kubelet probes, with keep lists); target allocator collectors for opt-in
tenant and platform ServiceMonitors/PodMonitors
(`denyFSAccessThroughSMs: true`); a central gateway collector whose
per-tenant exporters (clones of a base exporter with tenant and environment
headers) are generated by a controller that restarts the gateway when
namespaces change. Platform data goes to two gateways with static headers.

Mapping to this chart (by configuration, none tested in a cluster):

- Tenant routing: selector with `tenant` and `env` groups, one destination,
  `tenantHeaders` for tenant/environment, static headers and mTLS in the
  exporter `config`; no controller and no restarts needed.
- Platform: two `platformExporters.metrics` entries.
- Sources: custom `prometheus/*` receivers and keep lists in collector config
  (apiserver, probes, external KSM/node-exporter without hostNetwork; KSM job
  needs `honor_labels: true`, because this chart reads `namespace`, not
  `exported_namespace`); target allocator collectors with the
  `tenantMetrics` / `platformMetrics` presets.
- Resources, security contexts, `memory_limiter`, cluster label: per
  collector config / `resourceAttributes`.

Gaps: (1) no case conversion in header templates (closed 2026-12-29:
`{tenant|upper}` and `{tenant|lower}`; `match` still compares the original value; an
unknown modifier fails the render); (2) schema rejects `denyFSAccessThroughSMs`
(verified by render; the bundled CRD has the field); (3) namespaces matching
the tenant code without an environment need an optional `env` group in the
selector or they go to the platform backend (to verify); (4) target
allocator path untested with this chart's presets.

Assessment (asked by Tom: which approach is better):

- All four gaps look closable without design changes: case modifier in
  templates (`ToUpperCase`), schema fix plus a render check that a target
  allocator discovering ServiceMonitors sets `denyFSAccessThroughSMs`,
  optional `env` group or separate "is tenant" vs "variables" patterns
  (test), target allocator tests on kind.
- This chart is better as architecture: no restarts or controller, no
  single-replica gateway hop, render-time validation, generic, logs too.
- The controller-based design has per-tenant exporter metrics (visibility);
  its isolation benefit is limited when queues use `block_on_overflow: true`.
  Our `partitioning` processor is new (contrib 0.164, alpha); routing
  connector and headers setter are alpha in both designs.
- Shared weakness: tenant attribution of scraped metrics relies on the
  `namespace` label; tenant ServiceMonitors with `honorLabels` might spoof it.
  Investigate before allowing tenant-authored monitors.
- Next: close gaps 1-3, then validate on a test cluster (headers/series,
  tenant changes). Possible addition: per-tenant send counts (e.g. count
  connector).

### 2026-12-28 - Public push, rename to hostel, chart README

- Pushed to GitHub after rewriting the unpushed history so it contains no
  references to company-internal setups (work log text, example
  identifiers, two commit messages); the two existing GitHub commits and the
  `upstream` branch kept their hashes (fast-forward push). Added the
  public-repository rule to "Read this document first" and `AGENTS.md`.
- Added `AGENTS.md` (agent instructions, working agreements, clone setup) for
  continuing on another machine with another agent.
- Final name `hostel` (Tom): repository `github.com/toamto94/hostel`, chart
  `charts/hostel` (moved on `upstream` first, then merged: pure rename), chart
  name `hostel`; Chart.yaml `home`/`sources` point to the repository. Name
  check: no Artifact Hub package `hostel`, no related GitHub project.
- Chart README is now fork-owned: `README.md.gotmpl` (status, how it works,
  quick start, limitations) rendered by helm-docs with the values table. The
  quick-start values render and both collector configs pass
  `otelcol-contrib 0.167.0 validate`.
- `hack/sync-upstream.sh` keeps fork `home`/`sources` and restores and
  regenerates the README. Tested in throwaway clones: no-op sync to 0.29.1
  (up to date, clean) and a merge to 0.29.0 (Chart.yaml and README conflicts
  resolved automatically, fork fields kept, `upstream-version` updated).

### 2026-12-28 - Automated render and routing tests

- Added `tests/` (pytest) and `.github/workflows/tests.yaml`:
  - `test_render.py`: `ci/` samples and the README quick start render; defaults
    add no tenant pipelines; invalid values fail with the expected message;
    golden files of both collector configs (`tests/golden`).
  - `test_routing.py`: rendered configs pass `otelcol-contrib validate`, then run
    in the real Collector against a local HTTP backend. Every OTLP metric, OTLP
    log and container log line must arrive exactly once at the expected
    destination with the expected headers, or not at all.
- Validation: all tests pass locally with Helm 3.19.0 and otelcol-contrib
  0.167.0. Deliberately breaking the template (removing the `mt.*` cleanup, the
  platform label filter, partitioning, regex anchoring, or combining match
  variables with `or`) makes the routing tests fail in each case.
- Not covered: `k8s_attributes`, Kubernetes events, scraping, RBAC and the
  operator (need a cluster), `tenantMetadata`/Kafka delivery, and the known
  duplicate group name gap.

### 2026-12-28 - First cluster run: kind test cluster

- Added `tests/kind`: kind cluster with three workers, two Loki and two Mimir
  endpoints (dev and prod, multi-tenancy on), Grafana, tagged probe apps in six
  namespaces, and `verify.py` (64 routing checks). Usage and expected routing:
  `tests/kind/README.md`.
- Requested by Tom: two endpoints each, tenants sharing nodes, tagged apps and
  Grafana. Platform data uses the prod endpoints under org `platform`, so two
  endpoints per signal are enough.
- Validated on Linux amd64 with kind 0.33.0, Kubernetes 1.37.0, operator
  0.162.0, collector 0.167.0; installed with Helm 3.19 and Helm 4.3, the latter
  from an empty cluster. 64 of 64 checks pass once the apps have been running
  for more than a minute. Not run on macOS or arm64.
- Works in a cluster: container logs, OTLP, cAdvisor, kube-state-metrics,
  tenants without a destination are dropped, collectors run under the older
  operator.
- Bugs found, not fixed:
  1. The first OTLP push of a new pod arrives before `k8s_attributes` knows the
     pod. The data gets the collector's own namespace and reaches the platform
     org. Seen for every restarted probe pod. The fix needs a decision on
     pushed data that cannot be attributed.
  2. `prometheus/pod_annotations` overwrites `job` with an empty value for pods
     without an `app.kubernetes.io/name` label; the collector then drops the
     whole scrape.
  3. The chart default needs cert-manager; a plain install fails without it.
- Also seen: Mimir rejects some `target_info` samples as out of order. The
  kubelet and cAdvisor jobs share `job` and `instance`, which probably causes
  it. Collectors have no toleration for control-plane nodes, so logs and
  metrics of those nodes are not collected by default.

### 2026-12-28 - End-to-end tests on kind in CI

- `tests/e2e/test_cluster.py` and `.github/workflows/e2e.yaml` create the
  `tests/kind` cluster and check that every probe signal reaches only its own
  backend, and that a tenant namespace added at runtime is routed without
  restarting a collector. Both pass on GitHub Actions (about 5 minutes).
- Known failures, marked `xfail`:
  - The first OTLP push of a new pod reaches the platform org. The collector's
    `OTEL_RESOURCE_ATTRIBUTES` carries its own namespace, which
    `resource_detection/env` adds to data that has none. Data without any
    namespace also goes to the platform exporters, so the fix must decide what
    happens to pushed data that cannot be attributed.
  - `prometheus/pod_annotations` sets an empty `job` for pods without an
    `app.kubernetes.io/name` label, so all their scraped metrics are lost.
- Not covered: Kubernetes events, backend outages, load, and OTLP senders that
  claim another pod's identity.

### 2026-12-28 - Drop unattributed pushed data, keep unlabelled scrapes

- Decision (Tom): pushed data that cannot be tied to a pod is dropped and
  counted, on both paths. Rejected: a separate destination, and keeping it on
  the platform path.
- `addUnattributedFilter` (`_multitenant.tpl`) adds
  `filter/<path>-unattributed-<signal>` directly after `k8s_attributes`, before
  `resource_detection` adds the collector's namespace. Pushed data is recognised
  by `otelcol.client.addr`, which scrapes, events and log files do not have
  (verified with 0.167.0). Counters: `otelcol_processor_filter_logs_filtered`
  and `otelcol_processor_filter_datapoints_filtered`, label `filter`.
- Consequence: the first pushes of a new pod are lost, also for platform pods.
  Host-network and external senders must set `k8s.namespace.name` themselves.
- `regex: (.+)` on the `job` rule in `_config.tpl` and
  `daemon_scrape_configs.yaml`: pods without `app.kubernetes.io/name` keep
  their metrics. This is an upstream bug; an upstream fix would remove the delta.
- Tests: the two `xfail` marks are gone; the kind probes no longer set the
  label, and the end-to-end checks include the time while pods start.
- Not solved: a sender that claims another namespace or pod in its resource
  attributes is still believed.

### 2026-12-28 - Take the tenant of pushed data from the connection

- Reproduced with the real 0.167.0 Collector and `k8s_attributes` against a fake
  Kubernetes API. A pod reached another tenant's backend by
  - setting `k8s.namespace.name`: `k8s_attributes` never overwrites attributes;
  - setting another pod's `k8s.pod.uid`, `k8s.pod.ip` or name: the pod
    association looks at them before the connection;
  - its own annotation `resource.opentelemetry.io/k8s.namespace.name`
    (`otel_annotations: true`), which replaces the extracted namespace even when
    the connection identifies the pod;
  - `target_info{"k8s.namespace.name"="..."}` on a scraped page: the Prometheus
    receiver copies these labels over the discovered resource attributes;
  - a data point label `namespace`, if pushed from a non-tenant namespace.
- Fix for pushed data: `addPushedIdentity` (`_multitenant.tpl`, replaces
  `addUnattributedFilter`) puts four processors first, see its comment. Moving
  `connection` to the top of the pod association is not enough, because of the
  first and third point. The separate `k8s_attributes/connection` extracts only
  the namespace, so no label or annotation setting can influence it. Collectors
  that receive no pushed data (`logs`) do not get these processors.
- Cost: four more pod watches per node, limited to the node's own pods.
- Fix for scraped pods: `labeldrop` of `k8s\..+` in the annotated pods job.
- The `namespace` data point label only counts on scraped metrics.
- Senders without a known pod may claim a non-tenant namespace, not a tenant one.
- Consequence: a gateway that forwards data of other pods to the daemon is seen
  as the sender of all of it. Trusted forwarders would need a new setting.
- `delete_key` removes only the first of two equal OTLP keys; use
  `delete_matching_keys` for anything security relevant.
- Not covered: custom scrape configs and tenant ServiceMonitors (`target_info`,
  `honorLabels`); a pod's first pushes from an address that a finished pod
  still holds in the API; traces, which have no tenant path.

### 2026-12-28 - Install without cert-manager by default

- Decision (Tom): the README quick start must work on a cluster without
  cert-manager. `opentelemetry-operator.admissionWebhooks.certManager.enabled`
  is now `false`, so Helm generates a self-signed webhook certificate.
- Validated on an empty kind cluster (Kubernetes 1.37.0, Helm 4.3): the quick
  start installs, the webhook rejects an invalid collector, and an upgrade
  renews the certificate. After an upgrade the webhook was inactive for about
  90 s, until the operator loaded the new certificate; `failurePolicy: Ignore`
  admits resources unchecked meanwhile. A collector change made in that window
  still rolled out, and 64 of 64 routing checks passed.
- With `certManager.enabled: true` the default render is identical to before.
  Not installed with a real cert-manager.
- Trade-off: the certificate expires after 365 days without a `helm upgrade`.
  Tools that render with `helm template` get a new certificate every time.

### 2026-12-28 - Resource hardening

- `memory_limiter` is an ordinary entry in the default processor lists; no new
  value. `applyMultiTenantConfig` moves it to the front at the end, before
  `k8s_attributes` and the pushed identity processors. It changes no data, so the
  spoofing protection is unaffected. Pipelines behind the routing connector have
  none: refusing there would lose data that was already accepted.
- 512 MiB memory limit for `daemon` and `logs`, no CPU limit. Idle use in the
  kind cluster is 75 to 117 MB per pod; this says little about large clusters.
- `GOMEMLIMIT` is 80% of the limit (Collector recommendation). The operator would
  set 100%.
- `limit_percentage` 75 and `spike_limit_percentage` 25: with the usual 80/20 the
  container peaked at 504 MiB in the test below, with 75/25 at 407 MiB.
- `batch` is deprecated since 2026-11-24. Replaced by the `queue_batch` processor,
  not by exporter batching: exporters are free-form (some have no
  `sending_queue`), and `queue_batch` keeps two properties of `batch`: it blocks
  when full, and it hides exporter errors from the receiver. Otherwise a full
  queue of one backend would make receivers send the whole batch again, which
  duplicates data of other tenants (receiver retries, from source reading).
- Base `metrics` and `logs` pipelines are removed if a platform or tenant path
  exists and `debug` is their only exporter. `traces` is unchanged.
- Overload test with the real 0.167.0 image and the `logs` config without
  `k8s_attributes`: 512 MiB container, 700000 lines of 1 KB waiting for a tenant
  whose backend is down for 35 s, and a platform namespace writing 5 lines per
  second to a healthy backend. One run each unless noted, 65 s:

  | Config | Out-of-memory restarts | Peak | Healthy backend: median / max delay | Lost |
  | --- | --- | --- | --- | --- |
  | before | 7 | 511 MiB | 3.4 s / 10.7 s, 149 of 275 lines duplicated | none |
  | now (two runs) | 0 | 407 MiB | 34 s / 62 s, no duplicates | none seen |
  | now, `sending_queue` limited to 50 MB | 0 | 381 MiB | 0.8 s / 10.3 s | about 94% of the waiting lines of the dead backend |

  "None seen": one of the two runs had 1000 lines not yet delivered at the end.
- Consequence: the collector survives, but the outage of one backend delays every
  tenant on the node, longer than the restarts did. Not solved here, because the
  alternative loses data. An on-disk queue (`sending_queue.storage`) might avoid
  both; request metadata survives it according to the exporterhelper README.
- A refusal can duplicate a few items: the limiter may switch between the platform
  and the tenant pipeline, and the receiver then sends both again (100 lines in
  one run).
- Validated: render and routing tests, and the end-to-end tests in a kind cluster.
  Not tested: metrics overload, many tenants, load over hours.
- Found on the way, also with the old chart: Mimir rejects some `target_info`
  samples as out of order, 0 to 6 per pod and minute, varying by pod. Only the
  `kubelet` job was seen; probably because the kubelet and cAdvisor receivers share
  job and instance and so write the same series. Not fixed.

### 2026-12-29 - On-disk queue for container logs

- Decision (Tom): build it into the chart. On by default, 1000 MiB per backend.
- One value, `logsCollection.diskQueueMiB`. The chart sets the queue, because exporter
  values are shared with the daemon, which has no directory on the host and does not
  run as root. Only OTLP exporters: others may have no `sending_queue` (not tested).
- Settings of the exporter win. If it sets `queue_size` or `sizer`, the chart sets
  neither, because a number of requests would be read as bytes. For the same reason
  `batch.sizer` becomes `items`: the batch would inherit `bytes`.
- `max_elapsed_time: 1h`: the default of 5 minutes drops the up to 10 requests being
  sent every 5 minutes of an outage. No limit would let requests that a backend always
  refuses with a retryable status block the queue forever.
- `fsync`: the collector does not start with a damaged queue file (reproduced by
  overwriting one). `recreate` of `file_storage` did not help, because bbolt panics in
  its own goroutine. No measurable cost, because each write holds a whole batch.
  The read offsets have the same risk, without `fsync`; unchanged.
- Compaction on rebound: without it the file keeps its largest size.
- Overload test as in "Resource hardening", with two tenants on the dead backend, one
  run each. The last three rows are from the trial before the chart change: no `fsync`,
  unlimited retries, and only the dead backend had a queue on disk.

  | Config | Peak memory | Peak disk | Healthy backend: median / max delay | Waiting lines lost |
  | --- | --- | --- | --- | --- |
  | memory (before) | 399 MiB | 0 | 35.5 s / 63 s | none |
  | rendered chart | 263 MiB | 787 MiB | 1.1 s / 20.6 s | none |
  | collector killed after 20 s | 185 MiB | 785 MiB | 1.0 s / 15.8 s | none; 1 line of the healthy backend, whose queue was in memory |
  | limit of 200 MB | 135 MiB | 215 MiB | 0.9 s / 12.1 s | about 74% |
  | disk full (200 MB volume) | 302 to 321 MiB | 200 MB | 1.1 s / 25 s | 76% and 99% (two runs) |

  With a full disk the exporter also sent empty requests without a tenant header. No
  request had data under the wrong tenant in any run.
- Validated: render and routing tests, and the end-to-end tests in a kind cluster. There,
  the dev Loki was stopped for 65 s and all log collectors were force-deleted
  meanwhile. Afterwards it had all 13 lines of each of the four tenant pods.
- Not tested: a real node crash, outages longer than a minute, slow or network disks,
  `otlp_grpc`.

### 2026-12-29 - Separate job name for cAdvisor

- The `cadvisor` preset now scrapes with job `cadvisor` instead of `kubelet`, a
  one-word change in the upstream file `templates/_config.tpl`. Requested by Tom
  after Mimir rejected `target_info` samples in a kind cluster.
- Cause: the kubelet and cAdvisor receivers shared job and instance, and Mimir
  builds one `target_info` series per job and instance. The late sample of a slow
  scrape was out of order. Measurements were not affected: the two endpoints have
  no metric in common except the series added to every scrape (`up`, `scrape_*`),
  which the `metrics_path` label of the kubelet job kept apart.
- `cadvisor` is the default `cadvisorSelector` of kubernetes-mixin. Breaking for
  dashboards and alerts that select container metrics with `job="kubelet"`.
- Validated: render and routing tests (41 passed; the 3 end-to-end tests were not
  run locally). Old and new config side by side for 60 s in the real 0.167.0
  Collector, sending to Mimir 3.2.7, with a stand-in kubelet, random cAdvisor
  delays, 2 s scrapes and 200 ms batches to provoke the error: 10 `target_info`
  samples rejected before, none after. Not run with the change in a cluster.

### 2026-12-29 - ServiceMonitors of platform apps

- Need (Tom): a team running a platform app adds a labelled ServiceMonitor and
  hostel picks it up, without a scrape config or a list of namespaces.
- One option, `platformMonitors`, off by default: it needs Kubernetes 1.30 and a
  tenant pattern and starts an extra service. It switches on the target allocator
  and the admission policy together, so nobody gets one without the other.
- `allowNamespaces`, `denyNamespaces` and the namespace selectors cannot express a
  name pattern. The `ValidatingAdmissionPolicy` can: CEL `matches` is RE2, like the
  routing, and uses the same regex helper. It covers all four monitor kinds,
  although only ServiceMonitors are picked up.
- The policy alone leaves a gap: monitors that existed before it stay, and Helm
  creates it after the collector. A default scrape class therefore drops all
  targets of monitors from tenant namespaces. It reads the monitor's namespace from
  `__tmp_prometheus_job_name`, an internal label of the Prometheus Operator library
  (checked in v0.94.1), because `job` is already the service name at that point.
  The end-to-end test covers it, so an upstream change would be noticed.
- `denyFSAccessThroughSMs` is always on. Otherwise a monitor can send the
  collector's service account token to its target.
- `label` is a string, because Helm would merge a map with the default label.
- Setting `serviceMonitorSelector` as well fails the render.
- Validated: render tests, and an end-to-end test in a kind cluster (Kubernetes
  1.37.0, target allocator 0.162.0 built from source): platform monitor arrives in
  the platform backend; tenant monitor is rejected; created while the policy was
  off, it is accepted but has no targets and no data arrives anywhere.
  By hand: monitors with `bearerTokenFile` or `caFile` are ignored.
  Not tested: a real cert-manager, monitors with credentials from a Secret.

### 2026-12-29 - Keep the collector's own pod out of other data

- Found in Tom's kind cluster and reproduced in another one: container logs had the
  collector's `k8s.pod.ip`, Kubernetes events its pod, node and host name. Pushed data
  and annotated pods also had the wrong `k8s.pod.ip`; node exporter, kubelet and
  cAdvisor metrics had the collector's pod and namespace (visible in `target_info`).
- Cause: `OTEL_RESOURCE_ATTRIBUTES` describes the collector's own pod, and the `env`
  detector of `resource_detection` adds each of these attributes to data without it.
  `k8s_attributes` did not extract `k8s.pod.ip`, so that one was always wrong.
- Fix: the `env` detector excludes `k8s.pod.name`, `k8s.pod.ip` and
  `k8s.namespace.name` (values can override it), and `kubernetesAttributes` extracts
  `k8s.pod.ip`. The environment variable is unchanged.
- The node attributes stay, because the collectors read logs and scrape on their own
  node. Events and objects come from the whole cluster through one collector, so
  `transform/objects-node` removes node and host again. It recognises them by the
  scope name of `k8s_objects`. The pod or node an event is about is in its body.
- Consequences: `target_info` of node exporter, kubelet and cAdvisor has no pod and
  namespace any more. The first log lines of a new pod can lack `k8s.pod.ip`.
- Not solved: pushes without a known pod (host network, outside the cluster) still get
  the node of the collector that receives them, and their client address as `k8s.pod.ip`.
- Validated: routing tests with the real 0.167.0 Collector, which fail on the old
  chart, and the end-to-end tests in a kind cluster.

### 2026-12-29 - Accept `denyFSAccessThroughSMs` in the values schema

- The schema rejected `targetAllocator.prometheusCR.denyFSAccessThroughSMs`, so
  only `platformMonitors` could set it. It is now a boolean in the schema, for
  users who configure the target allocator themselves.
- The chart sets no default for them: it is off, as in the operator, unless they set
  it. With `platformMonitors` it stays on, even if the values say `false`.
- Validated: render tests and the routing tests with the real 0.167.0 Collector.
  Not run in a cluster.

### 2026-12-29 - Logo

- hostel has its own logo (Tom approved it): an "h" that is also a bunk bed with two
  guests. Files are in `docs/logo`; the lettering is Nunito ExtraBold as outlines.
- The chart icon was the OpenTelemetry logo, and Apache-2.0 grants no trademark
  rights. `Chart.yaml` now points to `docs/logo/hostel-icon.png` on `main`, and
  `hack/sync-upstream.sh` keeps that icon.
- No trademark search was done.

### 2026-12-29 - License

- Tom chose Apache-2.0 for the whole repository, the license of the upstream chart
  and of all bundled charts and CRDs (checked in their repositories).
- `LICENSE` and `NOTICE` are in the repository root and in `charts/hostel`, so the
  packaged chart contains them too. `NOTICE` includes the Prometheus Operator's
  notice, because its CRDs are bundled; the other upstream repositories have none.
- The upstream files changed so far say so at the top, as section 4(b) of the license
  requires. `hack/sync-upstream.sh` keeps that comment in `Chart.yaml`.
- Validated: rendered manifests are unchanged, `helm lint`, render and routing tests,
  and both files are in the output of `helm package`.

### 2026-12-29 - Installation and operations guide

- Added `docs/operations.md`: install, upgrade, uninstall, add and remove tenants,
  find missing data. Settings stay in the chart README; the guide links to them.
- Removing a tenant whose namespace stays: a destination with the `nop` exporter.
  Narrowing the selector instead would send the data to the platform backends.
- Checked in a kind cluster (Kubernetes 1.37.0, Helm 3.19): install, uninstall and
  reinstall, the diagnosis commands, the `nop` destination, a login header from a
  Secret, tolerations for control plane nodes, the error messages for a wrong host,
  a wrong path and a missing header, and a namespace that misses the pattern.
  Not checked: Pod Security Standards, the 5 minute retry limit, backends with a login.
- Found: the collectors serve their own metrics on localhost only, so the
  `*-collector-monitoring` services lead nowhere and nothing collects the counters
  of dropped data. Alerts on them need a chart change.

### 2026-12-29 - Own role for every service account

- Before: one ClusterRole from the upstream chart, shared by all collectors and the
  target allocator. It could read all Secrets, change every Lease in the cluster
  (including those of the nodes and the control plane) and, before Kubernetes 1.33,
  use `nodes/proxy`, which also allows running commands in pods.
- Now `templates/_rbac.tpl` derives the rules from the final config of each collector.
  Only components that a pipeline or the service uses count. Deriving them from the
  presets, as upstream does, would miss components that users configure themselves.
- The leader election lease moved to a Role in its namespace, limited by name.
- The bindings have new names, because Kubernetes does not allow changing the role of an
  existing binding. The upgrade from the old chart worked in kind.
- Conditions come from the source of the 0.167.0 components. The API server's audit log
  in a kind cluster showed that the collectors use nothing else.
- Target allocator and Secrets: it watches Secrets of its own namespace, but hands their
  content out only over mTLS, which the chart does not set up. The namespace also holds
  the webhook key and the Helm release with all values. So no access; the price is a
  repeated "forbidden" error in its log and up to 15 s more at start. The operator also
  prints warnings about missing rules, partly also with the old role.
- Kubelet certificates: new `presets.kubeletTLS`, for the kubelet and cAdvisor scrapes
  and `kubelet_stats`. The default still accepts any certificate, because kubeadm and
  kind create self-signed ones and the metrics would be lost. The risk is limited: the
  token goes to the collector's own node, not over the network. Going through the API
  server instead would need `nodes/proxy`.
- Not changed: roles of the operator, kube-state-metrics and OpAMP bridge.
- Validated: render and routing tests; end-to-end tests in a kind cluster (Kubernetes
  1.37.0); by hand `kubeletMetrics` and `clusterMetrics`, and kubelet verification with
  `serverTLSBootstrap` and approved certificates (all targets up), and with a wrong CA
  (`x509: certificate signed by unknown authority`). Not tested: managed clusters,
  OpenShift, Kubernetes before 1.33, `k8s_observer`.

### 2026-12-29 - Report names that nearly match the tenant pattern

- New `tenantNamespaceSelector.nearMiss`: a looser regex (`pattern`) and `action`
  `warn` (default) or `drop`. Off without a pattern; the config is then unchanged.
- The `count` connector reads the platform pipeline after the tenants are removed, so
  the regex may match tenants, too. It counts items per namespace, and `debug/near-miss`
  logs only names and numbers. The counts are not sent to a backend: they are delta sums,
  which Prometheus-compatible backends reject by default.
- `drop` splits the pipeline with a `forward` connector, so that `filter/near-miss-*`
  drops and counts the data after `count` has seen it.
- Two traits of `count` 0.167.0 (source): it also counts all metrics unless `metrics`
  has an entry of its own, and it sends an empty request when nothing matched.
- Validated: render tests and routing tests with the real 0.167.0 Collector. Not run in
  a cluster.

### 2026-12-29 - Collect from control plane nodes

- New `presets.controlPlaneNodes`, on for `daemon` and `logs`, adds the control plane
  taint to the collector's tolerations. A preset instead of a default list, because a
  list in `collectors.<name>` would replace the user's `defaultCRConfig.tolerations`.
- Only `NoSchedule`; distributions with other taints (e.g. `NoExecute`) need their own
  tolerations. Metrics of etcd, the scheduler and the controller manager are not covered.
- Validated: render and routing tests; in kind (Kubernetes 1.37.0) container logs, kubelet,
  cAdvisor and node-exporter metrics of the control plane node reach the platform backend
  (new end-to-end test), and switching it off removes both collectors from that node.

### 2026-12-29 - Release workflow

- `.github/workflows/release.yaml` packages the chart, pushes it to
  `oci://ghcr.io/toamto94/charts/hostel` and creates a tag with a GitHub release. The
  `charts/` part of the address leaves `ghcr.io/toamto94/hostel` free for an image.
- It is started by hand only. A tag or a version change as trigger was rejected,
  because publishing must stay a separate decision and cannot be fully undone.
- It stops unless it runs on `main`, the entered version equals `Chart.yaml`, the
  version is new, and `tests` and `e2e` have passed for exactly this commit.
- The installation docs use the published address.
- GitHub's docs disagree on whether a package first created by a workflow is private
  or takes the visibility of the repository. In practice it was public at once.
- Not included: signing or provenance of the chart, a listing on Artifact Hub.
- Validated: `actionlint`; the check step against the real runs on `main` (passes for the
  current commit; refuses another branch, a wrong version, a commit without passed
  tests, and with a stubbed answer an existing tag); package, push, refused second
  push and pull with a local registry; the pulled chart renders the same manifests.
- Released 0.1.0 from `aa257e3` with Tom's approval: both jobs passed, tag and GitHub
  release exist, and ghcr.io serves the chart's manifest without a login. Not tested: a
  complete download and install from ghcr.io (its download host was blocked here).

### 2026-12-29 - No collector node on pushes without a known pod

- Pushed metrics and logs from host-network pods or from outside the cluster got the
  node of the collector that received them.
- The sender's node cannot be derived. The service leads host-network pods to the
  collector on their own node, but not if they use a pod address or the headless
  service, and address translation can make an outside sender look like a node.
- So without a known pod, `transform/pushed-node-*` removes the `host.*` and
  `k8s.node.*` attributes that `resource_detection` added and keeps those the sender
  set. `k8s.node.name` is now accepted from such senders, unverified like their
  namespace. Known pods still cannot choose their node.
- Consequence: host-network pods on the collector's node lose a node name that was
  usually right, unless they set it.
- Not changed: their client address as `k8s.pod.ip`, and traces.
- Validated: routing tests with the real 0.167.0 Collector, which fail on the old chart.

### 2026-12-29 - Counters of dropped data in the platform backend

- Before: nothing scraped the collectors, and after a fresh install their metrics were
  on localhost only. Cause: the operator's webhook adds the address `0.0.0.0`, but it
  does not run yet when Helm creates the collectors, and its failure is ignored. A
  later change of the collector adds the address. Both cases reproduced in kind by
  creating a collector (server-side dry run) with and without the operator.
- Now `defaultCRConfig.config` sets the address, and the new preset
  `prometheus.collectors` of the `daemon` scrapes the collectors on its own node.
  Scraping instead of pushing (OTLP reader), because it needs no second path past the
  tenant routing and shows with `up` when a collector does not answer.
- `target_info` of these scrapes is dropped: its random `service_instance_id` replaced
  `instance`, so every restart would have started new series.
- About 155 series per collector pod in the kind cluster.
- `docs/alerts.yaml`: failure counters are only created by the first failure, so
  `increase` alone misses a single loss. The expressions also match new series.
- The counters are per exporter, not per tenant. Partial success responses of a backend
  count as sent (exporter source, 0.167.0), so they raise no alert.
- Validated: render and routing tests; end-to-end tests in a kind cluster, including a
  tenant without a destination and a sample that Mimir refuses. The rules were loaded
  into the ruler of Mimir 3.2.7, where the one for refused data fired. Names and labels
  of the queue and memory counters were checked with the real Collector, but those two
  failures were not provoked in the cluster. Not tested: backends that add `_total`, `mimirtool`.

### 2026-12-29 - Separate queues for the tenants of a destination

- Problem: tenants of a destination shared one queue per collector. If the backend limits
  a noisy tenant (429), its retries hold up everyone in that queue.
- Decision (Tom): split the queue in 16 and keep the disk limit as the total. Rejected:
  more disk per queue (up to 4 GB per backend and node), and only documenting that a noisy
  tenant can get its own destination.
- `partitioning` adds the first hex digit of the tenant's MD5 to the request metadata
  (`tenant_queue`), and `routing/tenant-<destination>-<signal>` picks one of 16 pipelines
  by it, once per request instead of once per record. A fixed number, because the
  exporter has no queue per tenant and one exporter per tenant needs a config change for
  every new tenant.
- Only OTLP exporters are split. Copies of others may not be safe, e.g. two `file`
  exporters with one path.
- `num_consumers: 1` for metrics: with 10, Mimir 3.2.7 rejected about 12% of the points as
  out of order after an outage; with 1, none (measured without the split).
- Rate limits: the 0.167.0 contrib Collector has none. `cardinality_guardian` works per
  metric and label, not per tenant, and only tags cumulative counters and histograms. Real
  backends: Loki 3.7.11 answers 429 to its rate and its stream limit, Mimir 3.2.7 to its
  rate limit; Mimir's series limit drops the extra series with status 200.
- Load tests, one run each: one tenant sends 10 MB/s for 45 s, a quiet tenant 5 items/s to
  the same destination; the backend accepts 4 MB/s of the noisy tenant. Delay of the
  quiet tenant, median / maximum:

  | | One queue | 16 queues |
  | --- | --- | --- |
  | logs, no limit in the backend | 0.1 s / 1.1 s | 0.0 s / 2.1 s |
  | logs | 37.8 s / 77.8 s, 140 of 300 lines still waiting | 0.1 s / 2.3 s |
  | metrics | 16.3 s / 26.8 s | 4.4 s / 13.5 s |
  | metrics, 8 MiB per queue in memory | not measured | 0.0 s / 1.0 s |

  Metrics stay slow without a limit in bytes, because the noisy tenant fills the memory
  and `memory_limiter` refuses the data of all. This limit is still to be added.
- All 16 disk queues full (backend down, 30 MB/s): 1296 MiB on disk for a limit of 1000 MiB,
  because each file grows in steps of 16 MiB; 190 MiB of memory; platform logs 0.9 s / 3.7 s.
- Cost with ten destinations, idle: about 20 to 30 MiB more memory per collector.
- Validated: render tests and routing tests with the real 0.167.0 Collector. Not tested:
  outages longer than a minute, several noisy tenants on one node with metrics.

### 2026-12-29 - On-disk queues for the daemon collector

- Decision (Tom): on disk, in a temporary volume of the pod.
- `presets.temporaryDiskQueue.sizeMiB`, 200 for `daemon`: the exporter queues of a collector
  without a host directory are in an `emptyDir`. Not a `hostPath`, because the collector
  that takes data from all pods would then run as root. A limit in memory instead loses
  data early: queued points took roughly seven times their size on the wire.
- No `sizeLimit` on the volume: exceeding it evicts the pod with all waiting data. The
  queues have their own limit.
- `num_consumers: 1` moved to `addExporters`, so that it also covers platform exporters and
  `splitTenantQueues: false`.
- Outage tests with the real 0.167.0 Collector, 512 MiB, metrics scraped every second,
  backend down for 40 to 45 s, one run each. The Kubernetes lookups were left out.

  | Config | Peak memory | Peak disk | Points of the dead backend lost | Platform scrapes lost |
  | --- | --- | --- | --- | --- |
  | memory, 40 tenants, 15000 points/s | 452 MiB | 0 | 37% | 12 of 39 |
  | disk, same load | 139 MiB | 128 MiB | none | none |
  | disk, 80 tenants, 12000 points/s with 500 bytes more per point, queues full | 228 MiB | 248 MiB | 41% | none |

  In memory, pushes of a tenant with a healthy backend were refused as well (13 times) and
  arrived up to 3.7 s late; on disk none were refused, at most 1 s late.
- A collector killed during the outage lost no scraped data of the dead backend, but one
  scrape and one push for healthy backends. A real Mimir 3.2.7 with default out-of-order
  settings stored all 87500 points after 35 s of outage.
- Validated: render, routing and permission tests. Not tested: outages longer than a minute,
  slow disks, disk pressure on the node.
