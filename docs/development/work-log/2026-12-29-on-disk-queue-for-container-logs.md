# On-disk queue for container logs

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
