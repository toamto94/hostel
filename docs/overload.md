# Backend outages and overload

What hostel does when a backend is down, a tenant sends too much or a collector runs short
of memory, and which settings change it.

## Memory

Each collector pod may use 512 MiB of memory (`collectors.<name>.resources`); raise
this for busy nodes. The other settings follow from the limit:

- `memory_limiter` runs first in every pipeline and refuses new data when the heap
  reaches 50% of the limit. OTLP senders are told to retry, container logs are read
  again later, and scraped metrics are lost for that interval.
- `GOMEMLIMIT` is 80% of the limit, so memory is cleaned up earlier. Set it in
  `env` to override it.

## When a backend is down

- **Container logs** wait in a queue on the node's disk, so other tenants are not
  delayed and a restart of the collector loses nothing from the queue. This applies
  to the OTLP (`otlp_http`, `otlp_grpc`) and `kafka` exporters of the `logs` collector.
- **Metrics, pushed data and events** of the `daemon` collector also wait on disk, but in
  a temporary volume of the pod (`emptyDir`), so that this collector needs no root. The
  data survives a crash of the collector, but not the deletion of the pod, for example by
  an upgrade during the outage.
- **Other exporter types** wait in memory. A long outage can fill it, and then data of all
  tenants is refused.

No PersistentVolume or StorageClass is needed. The container logs are in
`/var/lib/otelcol/queue` on the node, next to the read offsets.

For the `daemon` collector:

- **Limit:** `collectors.daemon.presets.temporaryDiskQueue.sizeMiB`, 200 MiB per backend
  and signal (metrics and logs count separately); 0 keeps the queues in memory. A
  tenant can use a quarter of it, 50 MiB, see
  [When one tenant sends too much](#when-one-tenant-sends-too-much). In a test with short
  labels, 12.5 MiB held about 130000 data points. So 50 MiB last about 4 hours for a tenant
  with 1000 series per node scraped every 30 seconds. Longer labels need more space.
- **Free disk:** up to 30% more than the limit for a tenant destination. With one platform
  backend and three destinations for both signals, keep about 2 GB free. It counts as
  ephemeral storage of the pod: a node that runs out of disk evicts pods, and the waiting
  data is lost.
- **Old samples:** Mimir rejects samples that are more than about an hour older than the
  newest of the tenant, unless `out_of_order_time_window` is set.

For container logs:

- **Free disk:** up to 1000 MiB per log backend on each node, plus about 10%. With one
  platform backend and three tenant destinations, keep about 5 GB free. The space is
  released when the queue has drained.
- **Limit:** `collectors.logs.presets.logsCollection.diskQueueMiB`; 0 keeps the queue in
  memory. A `sending_queue.queue_size` in an exporter's `config` replaces the limit for
  that exporter. A tenant can use a quarter of the limit.
- **Queue full:** new logs for that queue are dropped and counted in
  `otelcol_exporter_enqueue_failed_log_records`. If the disk itself is full, most
  waiting logs are lost, so keep the limit below the free space.
- **Long outages:** a request is given up after one hour of retries
  (`retry_on_failure.max_elapsed_time`). Up to 10 requests per queue are retried at a
  time; the others wait without a time limit.
- **Refused data does not wait:** if a backend answers with a permanent error, such as 401
  or 403 for a wrong or expired login, the data is dropped at once.
- **Lost node:** logs that wait on its disk are lost with it.
- **Renamed or removed exporters** leave their queue file behind. Delete it by hand.

## When one tenant sends too much

The tenants of a destination are spread over 4 queues by a hash of the `tenant`
variable. A tenant that sends more than the backend accepts fills only its own queue.
New tenants need no config change. This applies to OTLP exporters, not to `kafka`, where
the tenants of a destination share one queue; `splitTenantQueues: false` goes back to one
queue.

- **Shared queues:** two tenants have a 1 in 4 chance of using the same queue, and then
  still delay each other. To separate a tenant for good, give it its own entry in
  `tenantDestinations`, before the others.
- **Queue of a tenant:** the exporter name ends in the queue, for example
  `otlp_http/tenant-dev-dc1-logs-loki.3`. The first digit of the tenant's MD5
  (`printf id001 | md5sum`) selects it: 0-3 is `.0`, 4-7 is `.1`, 8-b is `.2`, c-f is `.3`.
- **Queue size:** the limit is the total, so each queue of a destination has a quarter:
  250 MiB of container logs by default. While the backend is down, a tenant that logs
  1 MB/s on a node loses new logs after about four minutes. Raise `diskQueueMiB` if that is
  too short. Without a `queue_size`, each queue in memory holds 1000 requests.
- **Rate and series limits** belong in the backend, because the Collector has none per
  tenant. Loki and Mimir have them. Rejected data (status 429) is retried and waits in
  the tenant's queue. Mimir drops series above its series limit without a retry.
- **Order of metrics:** each metrics queue, also that of a platform backend, sends one request at a time (`num_consumers: 1`),
  because Mimir rejects samples that arrive out of order.
- **Not separated:** the memory and CPU of the collector, which all tenants on a node use.

The `metrics` and `logs` pipelines, which only print a summary with the `debug`
exporter, are left out when a platform or tenant path replaces them. Give such a
pipeline another `debug` exporter to keep it. Any other exporter there stops the
installation with an error, because it would receive the data of all tenants.

## Limit the metrics of one pod

By default, a pod with the annotation `prometheus.io/scrape: "true"` can expose any number of
series. A very large metrics page can fill the memory of the collector on its node, which
then also refuses the metrics of other pods. To set a limit per pod:

```yaml
collectors:
  daemon:
    config:
      receivers:
        prometheus/pod_annotations:
          config:
            global:
              sample_limit: 50000
```

A pod above the limit loses **all** its scraped metrics, not only the surplus. Its `up` metric is
then 0, and the collector logs `sample limit exceeded`. Choose a limit well above your largest
normal pod: `scrape_samples_post_metric_relabeling` shows how many series each pod has, also
above the limit. Both metrics are in the backend that gets the metrics of the pod.

## Alerts for lost data

The `daemon` collector scrapes the metrics of all collectors on its node (job
`hostel-collector`) and sends them to `platformDestination.exporters.metrics`, including the
counters of dropped data. Example alerts:
[alerts.yaml](alerts.yaml).

For this, every pod in the cluster can read the collectors' metrics on port 8888
without a login. They contain counters and the names of your destinations, but no
collected data. Use a NetworkPolicy if tenants must not see them. To switch the scrape
off, set `collectors.daemon.presets.prometheus.collectors.enabled: false`.
