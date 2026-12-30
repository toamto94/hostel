# Install and operate hostel

How to install hostel, add and remove tenants, and find out why data is missing.
How hostel works and all settings: [chart README](../charts/hostel/README.md).

The commands assume the Helm release `hostel` in the namespace `hostel`. With
another release name, replace the `hostel-` prefix of pods and services. The
examples use namespaces like `id001-shop-dev-dc1`: tenant `id001`, environment
`dev`, datacenter `dc1`.

- [Install](#install)
- [Upgrade and uninstall](#upgrade-and-uninstall)
- [Add a tenant](#add-a-tenant)
- [Remove a tenant](#remove-a-tenant)
- [Get alerts for lost data](#get-alerts-for-lost-data)
- [Find missing data](#find-missing-data)

## Install

### Before you start

- Helm 3 or 4, and `kubectl` with cluster admin rights: the chart creates custom
  resource definitions, cluster roles and webhooks.
- A backend for each destination that accepts OTLP, such as Mimir for metrics and
  Loki for logs. hostel does not install backends.
- A namespace naming rule that tells tenants apart. Everything else depends on it.
- About 1.1 GB of free disk per log backend on every node, below `/var/lib/otelcol`.
  Container logs wait there while a backend is down, see
  [When a backend is down](overload.md#when-a-backend-is-down).
- If the cluster enforces Pod Security Standards, the `hostel` namespace needs the
  level `privileged`: the `logs` collector runs as root and reads log files of the
  node, and node-exporter uses the host network.

### 1. Write the values

Start from the [quick start values](../charts/hostel/README.md#quick-start) and
save them as `values.yaml`. Four settings decide where data goes:

| Setting | Decides |
| --- | --- |
| `tenantNamespaceSelector` | which namespaces are tenants, and the variables `{tenant}`, `{env}`, ... |
| `tenantDestinations` | which backend a tenant's data goes to; the first match wins |
| `tenantHeaders` | which tenant the backend stores the data under; `{tenant\|upper}` sends it in uppercase |
| `platformDestination` | where data of all other namespaces and of the nodes goes |

A regex must match the whole namespace name. **A namespace that does not match is
a platform namespace, so its data goes to the platform backends**, also if the
name only has a typo. Check the pattern against the real names first:

```console
kubectl get namespaces -o name | sed 's|^namespace/||' |
  perl -ne 'print((/^(?:(?P<tenant>id[0-9]{3})-.+-(?P<env>dev|prod)-(?P<dc>dc1|dc2))$/ ? "tenant    " : "platform  ") . $_)'
```

To find such names later, too, see [Report misspelled names](#report-misspelled-names).

If a backend needs a login, keep it in a Secret in the `hostel` namespace and
pass it on as an environment variable:

```yaml
extraEnvs:
  - name: BACKEND_AUTH
    valueFrom: {secretKeyRef: {name: backend-auth, key: authorization}}
platformDestination:
  exporters:
    logs:
      - name: central
        type: otlp_http
        endpoint: https://loki-platform.example.com/otlp
        config: {headers: {Authorization: "${env:BACKEND_AUTH}"}}
```

Use `config.headers` in `tenantDestinations` too. `config.auth` does not work
there together with `tenantHeaders`.

Collectors run on every node without a taint and on control plane nodes with the usual
taint `node-role.kubernetes.io/control-plane:NoSchedule`. There they request 200m CPU
and 512 MiB of memory in total, and the queue for container logs may share a disk with
etcd. To leave the control plane nodes out:

```yaml
collectors:
  daemon: {presets: {controlPlaneNodes: {enabled: false}}}
  logs: {presets: {controlPlaneNodes: {enabled: false}}}
```

For nodes with other taints, add them; this does not change the control plane setting:

```yaml
defaultCRConfig:
  tolerations:
    - {key: dedicated, operator: Exists, effect: NoSchedule}
```

### 2. Install the chart

```console
VERSION=0.4.0
helm upgrade --install hostel oci://ghcr.io/toamto94/charts/hostel --version $VERSION \
  --namespace hostel --create-namespace -f values.yaml --wait
```

Choose the version from the [releases](https://github.com/toamto94/hostel/releases).
To install an unreleased state, clone the repository and use the path
`charts/hostel` instead of the `oci://` address, without `--version`.

Use a values file, not `--set`, because the templates contain braces.

### 3. Check the installation

```console
kubectl -n hostel get pods -o wide
kubectl -n hostel get daemonsets
```

Expect one `hostel-daemon-collector` and one `hostel-logs-collector` pod per node,
all ready. `helm --wait` does not wait for these, because the operator creates
them afterwards. That takes a few seconds, or up to about three minutes if hostel
was uninstalled just before, because the new operator waits for the old one's lease.

Then look in the platform backend for the metric `up`. It should be 1 for the jobs
`node-exporter`, `kubelet` and `cadvisor` on every node with a collector, and for
`hostel-collector` once per collector pod. Some backends put the namespace in front
of the job name, for example `hostel/hostel-collector`.

Only log lines written after the installation are collected.

## Upgrade and uninstall

Change `values.yaml` or choose a newer version, then run the `helm upgrade` command
from step 2 again. Before a new version, read its
[upgrade notes](../charts/hostel/UPGRADING.md). Changed collector settings restart the collectors node by node.
The `logs` collector continues where it stopped. Data that applications push to a
node while its `daemon` collector restarts is lost unless they retry.

Helm does not update custom resource definitions. For a new version,
run this in an empty directory:

```console
helm pull oci://ghcr.io/toamto94/charts/hostel --version $VERSION --untar
kubectl apply --server-side --force-conflicts \
  -f hostel/charts/otel-crds/crds \
  -f hostel/charts/prometheus-crds/crds
```

Skip the second directory if something else in the cluster, such as
kube-prometheus-stack, manages the `monitoring.coreos.com` definitions. In that
case also set `crds.installPrometheus: false`.

Run `helm upgrade` at least once a year, because it renews the operator's webhook
certificate, or use cert-manager (see [Limitations](../charts/hostel/README.md#limitations)).

To uninstall:

```console
helm uninstall hostel --namespace hostel
```

This leaves behind the namespace, the custom resource definitions and the
directory `/var/lib/otelcol` on every node, which holds the read positions of the
log files and container logs that were still waiting for a backend. Deleting the definitions also deletes every object of these kinds in
the cluster, including ServiceMonitors of other teams.

## Add a tenant

### A namespace that fits the pattern

Nothing changes in hostel, and nothing restarts:

1. Create the namespace with a name that matches the pattern and an existing
   destination, for example `id004-shop-dev-dc1`.
2. Prepare the backend if it needs it: limits for the new tenant, and in Grafana a
   data source that sends the tenant's header, such as `X-Scope-OrgID: id004`.
   Mimir and Loki create the tenant itself with the first data.
3. Tell the team what is collected:

   | Data | What the team does |
   | --- | --- |
   | Container logs | Nothing, stdout and stderr are collected. |
   | CPU, memory, restarts and events | Nothing. |
   | Metrics of the application | Annotate the pod, not the Deployment: `prometheus.io/scrape: "true"`, `prometheus.io/port: "8080"`, and `prometheus.io/path` if it is not `/metrics`. |
   | Pushed metrics and logs (OTLP) | Send to `hostel-daemon-collector.hostel.svc:4317` (gRPC) or `http://hostel-daemon-collector.hostel.svc:4318` (HTTP). |

   Traces are accepted but not stored anywhere by default.
4. Check that data arrives, after about a minute. `up{namespace="id004-shop-dev-dc1"}`
   in Mimir shows annotated pods, `{k8s_namespace_name="id004-shop-dev-dc1"}` in
   Loki shows the logs. Query with the tenant's header.

### Report misspelled names

`id001-myns-dve-dc1` is a platform namespace for hostel, because `dve` is no
environment. Describe names that are meant to be tenants with a second, looser regex:

```yaml
tenantNamespaceSelector:
  nearMiss:
    pattern: "id-?[0-9].*"
```

It must also match the whole name, and tenant namespaces may match it, too. It must
not match real platform namespaces.

Data of a namespace that only matches `nearMiss.pattern` is reported and goes to the
platform backends. To drop it instead, so that it never gets to the platform team, add a
filter to the platform destination:

```yaml
platformDestination:
  processors: {metrics: [filter/misspelled], logs: [filter/misspelled]}
defaultCRConfig:
  config:
    processors:
      filter/misspelled:
        log_conditions:
          - conditions: ['IsMatch(resource.attributes["k8s.namespace.name"], "^id-?[0-9]")']
        metric_conditions:
          - conditions: ['IsMatch(resource.attributes["k8s.namespace.name"], "^id-?[0-9]") or IsMatch(datapoint.attributes["namespace"], "^id-?[0-9]")']
```

The report is in the log of the collector on the pod's node, with the number of
items per namespace. This lists the names:

```console
kubectl -n hostel logs --prefix --tail=-1 --since=1h --max-log-requests=100 \
  -l 'app.kubernetes.io/name in (hostel-daemon-collector, hostel-logs-collector)' |
  grep -o 'hostel.near_miss[^}]*}' | sort | uniq -c
```

The example alert `HostelTenantNamespaceMisspelled` tells you when to look, see
[Get alerts for lost data](#get-alerts-for-lost-data).

It works only for signals with `platformDestination.exporters`. To fix a name, create the namespace
again with the right one; Kubernetes cannot rename it.

### A new environment, datacenter or name pattern

Extend the pattern and add the destination in the same upgrade. Each group name may
appear only once, so extend the group: `(?P<env>dev|prod|qa)`. With only the
pattern, the tenant's data is dropped. With only the destination, it goes to the
platform backends.

### A tenant with its own backend

Add an entry for the tenant **above** the general ones, because the first match
wins:

```yaml
tenantDestinations:
  - name: id004
    match: {tenant: id004}
    exporters:
      metrics: [{name: mimir, type: otlp_http, endpoint: https://mimir-id004.example.com/otlp}]
      logs: [{name: loki, type: otlp_http, endpoint: https://loki-id004.example.com/otlp}]
  - name: dev-dc1
    # ... the existing entries
```

A signal that an entry has no exporter for is dropped; it does not fall through to
the next entry. Helm replaces lists as a whole, so always keep all entries in the
file.

## Remove a tenant

**Delete the namespace.** hostel needs no change. The data already stored stays in
the backend until its retention ends or you delete it there. Remove the tenant's
own entry in `tenantDestinations`, if there is one, and its data source.

**Keep the namespace but stop storing its data.** Add an entry that discards it
above all others:

```yaml
tenantDestinations:
  - name: discard
    match: {tenant: [id002, id007]}
    exporters:
      metrics: [{name: drop, type: nop, tenantHeaders: false}]
      logs: [{name: drop, type: nop, tenantHeaders: false}]
```

Do not change `tenantNamespaceSelector` for this. A namespace that no longer
matches counts as a platform namespace, and its data goes to the platform
backends. For the same reason, retire an environment by removing its destination
first, and shorten the pattern only when its namespaces are gone.

## Get alerts for lost data

The collectors count the data they drop, and hostel sends these counters to the
platform metrics backend (`platformDestination.exporters.metrics`). Example alerts are in
[alerts.yaml](alerts.yaml). Download the file and load it there, for Mimir with:

```console
mimirtool rules load alerts.yaml --address=https://mimir-platform.example.com --id=<platform tenant>
```

| Alert | Meaning |
| --- | --- |
| `HostelBackendRefusesData` | Data was **lost**: the backend refused it or was down for too long. |
| `HostelQueueFull` | Data was **lost**: too much was waiting for the backend. |
| `HostelTenantWithoutDestination` | Tenant data is **dropped**, because no entry in `tenantDestinations` matches. |
| `HostelTenantNamespaceMisspelled` | A namespace looks like a tenant but does not match the pattern. Its data goes to the platform backends, unless a filter of yours drops it. Needs `nearMiss.pattern`, see [Report misspelled names](#report-misspelled-names). |
| `HostelPushedDataWithoutPod` | Pushed data of an unknown sender is **dropped**. |
| `HostelQueueFilling` | Nothing is lost yet, but the backend is slow or down, or limits one tenant (only one queue fills). |
| `HostelCollectorShortOfMemory` | A collector does not accept some new data: it is short of memory, or senders give up before they get an answer. |
| `HostelCollectorMetricsMissing` | The counters do not arrive, so the other alerts cannot fire. |

The label `exporter` names the destination, the signal and, for tenant OTLP exporters,
one of 4 queues (`.0` to `.3`). The counters do not name the tenant or namespace, but
each tenant uses only one queue, see
[What does the collector count?](#3-what-does-the-collector-count)

One dead backend can raise up to 4 alerts per tenant destination and signal. To get one
notification for them, group by `alertname` and not by `exporter` in Alertmanager
(`group_by: [alertname]`).

Not covered: samples or log lines that a backend rejects in an otherwise successful
response (`Partial success response` in the collector's log), and an outage of the
platform metrics backend itself. Watch that backend from somewhere else.

## Find missing data

### 1. Where should the data go?

| Symptom | Likely cause |
| --- | --- |
| Data of one namespace is in the platform backend | The name does not match the whole `tenantNamespaceSelector` pattern, see [Report misspelled names](#report-misspelled-names). With `labels`: the namespace has no tenant label. |
| `changing the labels … needs the permission to assign the tenant` | The user or tool may not set tenant labels, see [Tenant labels](permissions.md#tenant-labels). |
| All data of one namespace is missing | No destination matches (step 3), or you query with the wrong tenant header. |
| All data of one backend is missing | The backend is down or refuses the data (steps 3 and 4). |
| All data of one node is missing | No collector runs there (step 2). |
| Only pushed data is missing | See [Pushed data](#pushed-data-otlp). |
| Only metrics of the application are missing | See [Application metrics](#application-metrics). |
| Only logs are missing | See [Container logs](#container-logs). |

### 2. Is there a collector on the pod's node?

Every pod is served by the collectors on its own node. Set the two names at the
top; `C` becomes the collector to look at. Use `daemon` for metrics, pushed data
and events, and `logs` for container logs.

```console
NS=id001-shop-dev-dc1 POD=my-pod COLLECTOR=daemon

NODE=$(kubectl -n $NS get pod $POD -o jsonpath='{.spec.nodeName}')
C=$(kubectl -n hostel get pod -o name --field-selector spec.nodeName=$NODE \
  -l app.kubernetes.io/name=hostel-$COLLECTOR-collector)
echo "node: $NODE collector: $C"
kubectl -n hostel get $C
```

- No collector: the node has a taint that the collectors do not tolerate, see [Install](#1-write-the-values).
- Not ready or restarting: `kubectl -n hostel logs $C --previous` and
  `kubectl -n hostel describe $C`. `OOMKilled` means it needs more memory, see
  [Backend outages and overload](overload.md).

### 3. What does the collector count?

Each collector counts what it sent and dropped since it started. The platform metrics
backend has these counters with the labels `pod` and `node`, for example
`otelcol_exporter_sent_log_records{node="worker-1"}`. To read them from the collector
directly, forward its port:

```console
kubectl -n hostel port-forward $C 8888
```

In a second terminal:

```console
curl -s localhost:8888/metrics | grep -v ' 0$' | grep -E \
  '^otelcol_(exporter_(sent|send_failed|enqueue_failed|queue_size)|processor_filter|receiver_refused)'
```

Exporters are named `<type>/tenant-<destination>-<signal>-<name>` and
`<type>/platform-<signal>-<name>`. Tenant OTLP exporters also end in the queue of the
tenant. The first digit that `printf id001 | md5sum` prints for the tenant `id001` tells
which: 0-3 is `.0`, 4-7 is `.1`, 8-b is `.2`, and c-f is `.3`. The numbers cover all pods
on the node.

| Counter grows | Meaning | What to do |
| --- | --- | --- |
| `exporter_sent_*` of the expected exporter | The backend accepted the data. | Check the tenant header and time range of your query. |
| `exporter_sent_*` with `debug/tenant-unmatched` | Tenant data without a destination was **dropped**. | Add or fix the entry in `tenantDestinations`. |
| `exporter_sent_*` with `debug/near-miss` | A namespace looks like a tenant, but does not match the pattern. | See [Report misspelled names](#report-misspelled-names). |
| `processor_filter_*` with the name of your own filter | Your filter **dropped** data. | Expected, if its conditions are right. See [Change data before it is sent](customize.md). |
| `exporter_send_failed_*` | The backend refused the data and it was **dropped**. | Read the error, step 4. |
| `exporter_queue_size` | Data waits, the backend is slow or down. | Read the error, step 4. |
| `exporter_enqueue_failed_*` | The queue is full and data was **dropped**. | Fix the backend, see [Backend outages and overload](overload.md). |
| `receiver_refused_*` | The collector is short of memory, or senders give up before they get an answer, for example because of a short timeout or because their pod is stopped. | Read the log, step 4: `Memory usage is above soft limit` or `context canceled`. |
| `processor_filter_*` with `unattributed` in `filter` | Pushed data without a known pod was **dropped**. | See [Pushed data](#pushed-data-otlp). |
| `processor_filter_*` with `filter/claimed-namespace-metrics` | Metrics whose `namespace` label names a tenant came from an own scrape job, a monitor or a pushing pod outside that tenant, and were **dropped**. | If a job may do that, see [Own scrape jobs](metrics.md#own-scrape-jobs). Otherwise rename the label in the app. |
| `processor_filter_*` with `filter/tenant-incomplete-*` | A tenant namespace has no value for a variable in `tenantNamespaceSelector.labels`. Its data was **dropped**. | Add the missing label to the namespace. |
| `processor_filter_*` with `filter/tenant-unknown-*` | The collector does not know a namespace, for example because it was deleted, or a sender in `trustedSenders` named a tenant namespace. The data was **dropped**. | Normal in small numbers. Otherwise check that the collector may read namespaces. |
| `processor_filter_*` with `filter/old-events` | Normal after a restart: events that were already sent. | See [Kubernetes events](#kubernetes-events). |
| `processor_filter_*` with exactly `filter/tenant-metrics`, `filter/tenant-logs`, `filter/platform-metrics` or `filter/platform-logs` | Normal in a collector that has only tenant or only platform destinations: it skips the other data. | Nothing. |

### 4. What does the collector log?

```console
kubectl -n hostel logs $C --since=10m |
  grep -E 'Exporting failed|Partial success|Memory usage is above'
```

`otelcol.component.id` names the exporter and `error` the reason:

| Message | Meaning | What to do |
| --- | --- | --- |
| `Exporting failed. Will retry` with `no such host`, `connection refused` or a timeout | The backend cannot be reached. The data waits. A request is dropped after 5 minutes of retries, or after one hour with a queue on disk (default). | Check the endpoint, DNS, network policies and the backend. |
| `Exporting failed. Will retry` with status code 429 | The backend limits this tenant. Its data waits, and is dropped when its queue is full. | Raise the tenant's limit in the backend, or reduce what it sends. |
| `Dropping data` with status code 401 or 403 | Login or tenant header is missing or wrong. | Check `config.headers` and `tenantHeaders`. |
| `Dropping data` with status code 404 | The path is wrong. | The endpoint of Mimir and Loki ends in `/otlp`, without `/v1/logs` or `/v1/metrics`. |
| `UNKNOWN_TOPIC_ID` | The Kafka topic was deleted and created again. The data waits. | Restart the collector's pods. Container logs that wait on disk are then sent; what waits in the `daemon` collector is lost. |
| `Partial success response` | The backend refused some of the data and says why. | Often a limit of the tenant or a sample that is too old. |
| `Exporting failed. Rejecting data` with `context canceled` | A sender gave up before it got an answer. | Nothing if its pod was stopped. Otherwise raise the timeout of the sender, and check whether the collector or its node is short of CPU. |
| `Memory usage is above soft limit` | New data is refused until memory is free again. | See [Backend outages and overload](overload.md). |

If the collector neither counts nor logs anything for the pod, continue with the
kind of data that is missing.

### Pushed data (OTLP)

- **The first pushes of a new pod are dropped** until the collector knows the pod.
  They count as `unattributed`. If the counter keeps growing, it is one of the
  next two cases.
- **Pods with `hostNetwork: true` and senders outside the cluster** cannot be tied
  to a pod, so their data is dropped. To accept it, give them a password, see
  [Trusted senders](routing.md#trusted-senders). They then set `k8s.namespace.name`
  themselves, and `k8s.node.name`, for example from `spec.nodeName` through the downward API.
- **A gateway or proxy in between** makes all data belong to the gateway's
  namespace. Let the applications send to hostel directly.
- **Connections time out on some nodes.** The service only leads to the collector on
  the same node, so nodes without a collector cannot send.
- HTTP status 200 only means that the collector received the data. It also comes
  back for data that is dropped later.

### Application metrics

Query `up{namespace="<namespace>"}` in the tenant's backend:

- **1**: scraping works. Check the name of the metric.
- **0**: the pod is found but does not answer. Check port, path and scheme
  (`prometheus.io/scheme`), and network policies that block the `hostel` namespace.
- **No result**: the pod is not picked up. The annotations must be on the pod
  (`spec.template.metadata` of a Deployment), and `"true"` needs the quotes.

ServiceMonitors only work for platform apps, see
[Platform apps with a ServiceMonitor](metrics.md#platform-apps-with-a-servicemonitor). In tenant namespaces, use the annotations.

### Container logs

- Only stdout and stderr are collected, not files inside the container.
- Lines written before hostel was installed on the node are not read.
- hostel leaves out the log lines of its own `logs` collector.

### Kubernetes events

One `daemon` collector reads the events of the whole cluster. When it stops, another one takes
over within about 25 seconds and first sends the events of the last 30 seconds again.

- So events from shortly before a restart can be stored twice. Both copies have the same
  `metadata.uid` and `metadata.resourceVersion`.
- Events are missing if no collector could take over for more than 30 seconds, for example
  while the only node restarts.
- Events are also missing if the clock of that collector's node is more than 30 seconds ahead.

### Still stuck?

Compare the configuration the collector really runs with your values:

```console
kubectl -n hostel get opentelemetrycollector hostel-daemon -o yaml
helm -n hostel get values hostel
```

Both can contain credentials if you put them in the values. Remove them before you
share the output.
