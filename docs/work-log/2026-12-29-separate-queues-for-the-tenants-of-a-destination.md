# Separate queues for the tenants of a destination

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
