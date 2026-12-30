# Upgrade guidelines

This file was modified for hostel. The sections with versions below come from the
upstream opentelemetry-kube-stack chart (see NOTICE).

## hostel 0.3.0 to 0.4.0

**Host-network pods and senders outside the cluster that push data (OTLP) are no longer
accepted until they have a login.** Everything else works with the values of 0.3.0. All
collectors restart. Container logs that wait on disk are still sent afterwards.

- **Pushed data of senders without a known pod is now dropped**, also if it names a namespace
  that is not a tenant. Until now a new tenant pod could do that and write into the platform
  backends.
  - To find affected senders, look for pushed data in the platform backends that has a
    `k8s.pod.ip`, but no `k8s.pod.name`.
  - To keep their data, give them a password, see
    [Trusted senders](https://github.com/toamto94/hostel/blob/main/docs/routing.md#trusted-senders).
    0.3.0 does not know `trustedSenders`, so set it in the same upgrade and switch the senders
    to the new port right after it.
- Each collector now decides once which tenant data belongs to, in the pipelines
  `metrics/entry` and `logs/entry`. Dropped pushed data is therefore counted once, under
  `filter/tenant-unattributed-<signal>`. Adjust dashboards and alerts that use
  `filter/platform-unattributed-<signal>`.
- If you add a receiver to `metrics/platform` or `metrics/tenant` directly, add it to the
  `metrics` pipeline instead. The same applies to logs.
- New: tenants can be recognized by
  [labels of the namespace](https://github.com/toamto94/hostel/blob/main/docs/routing.md#tenants-by-namespace-label).

## hostel 0.2.0 to 0.3.0

Values with `platformExporters` or `nearMiss.action: drop` stop the upgrade with an error
until you change them as described here. All collectors restart.

**Upgrade while all backends work.** Otherwise some container logs that wait for a tenant's
backend stay behind, see "4 instead of 16 queues per tenant destination".

### `platformExporters` is now `platformDestination.exporters`

The platform destination now looks like a tenant destination. Move the content one level
down; the entries stay the same:

```yaml
# before
platformExporters:
  metrics: [{name: central, type: otlp_http, endpoint: https://mimir.example.com/otlp}]

# after
platformDestination:
  exporters:
    metrics: [{name: central, type: otlp_http, endpoint: https://mimir.example.com/otlp}]
```

The names and queues of the platform exporters do not change, so their waiting data is
still sent.

### `nearMiss.action` is removed

Misspelled names are always reported. Remove `action: warn`. Replace `action: drop` with a
filter in `platformDestination.processors`, see
[Report misspelled names](https://github.com/toamto94/hostel/blob/main/docs/operations.md#report-misspelled-names).

### Own pipelines cannot bypass the routing

If a collector routes a signal, an own metrics or logs pipeline with the same
receiver and an exporter other than `debug` now fails, because it would send the data of
all tenants to one place. Use `processors` and `exporters` of a destination instead, or
give the pipeline a receiver of its own.

### 4 instead of 16 queues per tenant destination

- The names of tenant OTLP exporters now end in `.0` to `.3` instead of `.0` to `.f`. Adjust
  dashboards and alerts that name a queue, and settings for these exporters under
  `collectors.<name>.config.exporters`.
- Each queue has a quarter of the limit instead of a sixteenth. The total is the same, so a
  tenant can bridge longer outages.
- **Container logs that wait on disk during the upgrade:** those in the old queues `.0` to
  `.3` are still sent, with the right tenant. Those in `.4` to `.f` are not. They stay in
  `/var/lib/otelcol/queue` on the node, for example in
  `exporter_otlp_http_tenant-dev-logs-loki.d_logs`. To send them, roll back with
  `helm rollback` until the backend has received them, then upgrade again.
- Delete the files with `.4` to `.f` in their name afterwards.
- Metrics, pushed data and events that wait on disk are lost when the `daemon` pods
  restart, as with every upgrade.

### Tenant attributes are now called `hostel.*`

This affects you only if your own processors read them: `mt.ns` is now `hostel.namespace`,
`mt.tenant` is `hostel.tenant`, and `mt.g.<group>` is `hostel.<group>`. Processors that you
inserted after `queue_batch` belong in `processors` of a destination now.

### Kafka exporters wait on disk

- `kafka` exporters now use the same disk space as OTLP exporters while the brokers are
  down: up to 1000 MiB of container logs, and 200 MiB per signal in the `daemon` collector,
  per exporter and node. Check the free disk space.
- They no longer need `tenantHeaders: false`. It does no harm.

## hostel 0.1.0 to 0.2.0

**Upgrade while all backends work.** Otherwise container logs that wait for a tenant's
backend stay behind, see "16 queues per tenant destination".

Values of 0.1.0 still work, except for own scrape jobs and target allocator setups (see
"Own scrape jobs cannot choose a tenant"). The custom resource definitions are unchanged.
All collectors restart. Kubernetes events of about 15 seconds are missing afterwards, until
another collector takes over reading them.

### Queues of the daemon collector on disk

- Metrics, pushed data and events that wait for an OTLP backend are now in a temporary
  volume of the pod, up to 200 MiB per backend and signal, plus up to 25%. Check the free
  disk space of the nodes, or set `collectors.daemon.presets.temporaryDiskQueue.sizeMiB: 0`
  to keep them in memory.
- The metrics exporters of the platform also send one request at a time, unless
  `num_consumers` is set.

### 16 queues per tenant destination

- Tenants of a destination no longer share one queue. Names of tenant OTLP exporters now
  end in `.0` to `.f`; adjust dashboards and alerts that use them, and settings for them
  under `collectors.<name>.config.exporters`.
- `queue_size` and `diskQueueMiB` are the total of the 16 queues. A tenant now has a
  sixteenth of the space, so raise them if tenants must bridge longer outages.
- Logs that wait on disk for a tenant destination during the upgrade are not sent, because
  the exporter names change. If you upgraded while a backend was down, set
  `splitTenantQueues: false` once it works again: the old names return and the waiting logs
  are sent. Then remove the setting.
- The files of the old exporters stay in `/var/lib/otelcol/queue` on every node, for example
  `exporter_otlp_http_tenant-dev-logs-loki_logs` next to the new `...-loki.0_logs`. Delete
  them when their logs have been sent.
- Metrics queues send one request at a time unless `num_consumers` is set.
- `splitTenantQueues: false` keeps one queue.

### Collectors on control plane nodes

The `daemon` and `logs` collectors now also run on nodes with the taint
`node-role.kubernetes.io/control-plane:NoSchedule`. Each of these nodes gets two more
pods (together 200m CPU and 512 MiB of memory requested), and the queue for container
logs may share a disk with etcd. To keep them off, set
`collectors.<name>.presets.controlPlaneNodes.enabled: false` for both.

### Own scrape jobs cannot choose a tenant

This affects you only if you added Prometheus receivers, use `scrape_configs_file`, or
configured `targetAllocator` or `platformMonitors`.

- Series whose `namespace` label names a tenant are dropped if the scraped pod is not in a
  tenant namespace. **Your own kube-state-metrics or cAdvisor job stops feeding tenants**
  until you list its receiver in `collectors.daemon.presets.tenantMetrics.trustedReceivers`.
- Monitors in tenant namespaces are no longer scraped by your own target allocator setup.
  Tenants can annotate their pods with `prometheus.io/scrape: "true"` instead.
- Labels that start with `k8s.` are removed from scraped metrics.

### Own metrics and pushed data

- The collectors serve their own metrics on port 8888 of the pod address, no longer only
  on localhost, and `platformExporters` receive them as job `hostel-collector`.
- Pushed data without a known pod, for example from host-network pods, no longer gets the
  node of the collector that received it. Senders can set `k8s.node.name` themselves.

## hostel before 0.1.0

Only for installations from a checkout older than the first release.

### One role per collector

- The shared ClusterRole `<release>-collector` is replaced by one role per collector and
  target allocator, with only the permissions its config needs. Bindings of your own to
  the old role stop working.
- Add rules to `clusterRole.rules` for components that the chart does not know (see
  [Permissions](https://github.com/toamto94/hostel/blob/main/docs/permissions.md)), for example the Kubernetes resolver of the
  `loadbalancing` exporter, or receivers inside a `receiver_creator`.
- The target allocator can no longer read Secrets, which monitors with credentials from
  a Secret need.
- The rules fit the default Collector image. Older images may need more, for example
  `replicasets` for `k8s.deployment.name`.

### No more collector pod on other data

- The collector's own `k8s.pod.name`, `k8s.pod.ip` and `k8s.namespace.name` are no
  longer added to data that lacks them. Adjust queries that select node exporter,
  kubelet or cAdvisor `target_info` by pod or namespace, or Kubernetes events by the
  collector's pod or node.
- `resource_detection` uses `env.attributes`, which old Collector images reject. The
  default image supports it.

### Container logs wait on disk

The `logs` collector now keeps logs that an OTLP backend does not accept yet in
`/var/lib/otelcol/queue` on the node, up to 1000 MiB per backend. Check that the nodes
have this much free disk, or lower
`collectors.logs.presets.logsCollection.diskQueueMiB` (0 keeps them in memory).

### Resource limits and `queue_batch`

- `collectors.daemon` and `collectors.logs` now set `resources`, which take
  precedence over `defaultCRConfig.resources`. Set them per collector.
- The default pipelines use `queue_batch` instead of the deprecated `batch`
  processor. If you override a processor list of these collectors that names
  `batch`, replace it with `queue_batch` or define `batch` yourself. Settings under
  `config.processors.batch` move to `config.processors.queue_batch.batch`:
  `send_batch_size` is `min_size`, `send_batch_max_size` is `max_size` and
  `timeout` is `flush_timeout`.
- Add `memory_limiter` to processor lists that you override.

## 0.27.4 to 0.28.0

The `kubernetesAttributes` preset now extracts `container.image.tags` instead of `container.image.tag`. `container.image.tags` is a list, not a string. If your queries or dashboards read `container.image.tag`, update them.

Collectors older than v0.152.0 fail to start with this preset, because they reject `container.image.tags`. On v0.152.0 and newer, the collector emits `container.image.tags` only when the `processor.k8sattributes.EmitV1K8sConventions` feature gate is on. The gate is on by default from v0.161.0 and off by default in earlier versions. On v0.152.0, the collector replaces any `container.image.tags` value that the resource already has. To keep that value, use v0.153.0 or newer.

If your collector is older than v0.152.0, if the gate is off, or if you want to keep `container.image.tag`, set the metadata list yourself and include `container.image.tag`. On Collector v0.161.0 and newer, also turn off the `processor.k8sattributes.DontEmitV0K8sConventions` feature gate. Otherwise the collector does not emit `container.image.tag`.

Your list replaces the preset's list, so include every attribute you need. This example sets the list for the `daemon` collector:

```yaml
collectors:
  daemon:
    config:
      processors:
        k8s_attributes:
          extract:
            metadata:
              - k8s.namespace.name
              - k8s.pod.name
              # ...the other attributes you need
              - container.image.tag
```

For other collectors, put the list under `collectors.<name>.config` for each one. To set it once for every collector that inherits `defaultCRConfig`, put it under `defaultCRConfig.config` instead. If `rewriteDeprecatedComponentNames` is `false`, use `k8sattributes` instead of `k8s_attributes`.

## 0.24.6 to 0.25.0

The chart now installs Operator 0.161.0. Since Operator 0.160.0, the `operator.networkpolicy` and `operand.networkpolicy` feature gates are disabled by default. See the [Operator 0.160.0 release notes](https://github.com/open-telemetry/opentelemetry-operator/releases/tag/v0.160.0).

Upgrading does not remove the NetworkPolicies that earlier versions created:

- The `opentelemetry-operator` NetworkPolicy keeps the API server IPs from when it was created. If those IPs change, the Operator can no longer reach the API server.
- A collector or TargetAllocator keeps its NetworkPolicy if the Operator webhook set `spec.networkPolicy.enabled: true` on it.

To remove them:

```sh
kubectl delete networkpolicy opentelemetry-operator -n <operator-namespace>
kubectl patch opentelemetrycollector <name> -n <namespace> --type merge -p '{"spec":{"networkPolicy":{"enabled":false}}}'
kubectl patch targetallocator <name> -n <namespace> --type merge -p '{"spec":{"networkPolicy":{"enabled":false}}}'
```

To keep creating NetworkPolicies, enable the feature gates:

```yaml
opentelemetry-operator:
  manager:
    featureGatesMap:
      operator.networkpolicy: true
      operand.networkpolicy: true
```

## 0.24.2 to 0.24.3

Default resource requests and limits were removed from `defaultCRConfig.resources` and `collectors.daemon.resources`. If you relied on these defaults, set them explicitly in your values. To retain the previous defaults:

```yaml
defaultCRConfig:
  resources:
    requests:
      memory: "64Mi"
      cpu: "250m"
    limits:
      memory: "128Mi"
      cpu: "250m"

collectors:
  daemon:
    resources:
      limits:
        cpu: 200m
        memory: 500Mi
      requests:
        cpu: 100m
        memory: 250Mi
```

## 0.19.0 to 0.19.1

> [!WARNING]
> The new component names only work with Collector images that recognize them. If you pin an older Collector image, set `rewriteDeprecatedComponentNames: false` (see below).

The chart now generates collector components using their new (non-deprecated) names to avoid the Collector's deprecation warning logs, for example `hostmetrics` -> `host_metrics` and `k8sattributes` -> `k8s_attributes`. See [#2282](https://github.com/open-telemetry/opentelemetry-helm-charts/pull/2282).

The new root-level value `rewriteDeprecatedComponentNames` (default `true`) also rewrites any deprecated component names found in your own `collector.config` to the new names before presets are merged. If both the old and new spelling are present for the same component, the new name wins and the old one is dropped. Please rename the components in your `collector.config` to their new names directly; the auto-rewrite will be removed in a future chart release.

If you are using a Collector image that does not recognize the new component names, set `rewriteDeprecatedComponentNames: false` to preserve the old names:

```yaml
rewriteDeprecatedComponentNames: false
```
