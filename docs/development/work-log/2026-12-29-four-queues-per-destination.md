# 4 instead of 16 queues per destination

- Reason: every queue repeats the exporters in the configuration, for each destination and
  signal. An outside review measured the cost of 16 queues after they were released.
- Decision (Tom): 4 queues. Rejected: 1 queue with the split as an option, because then a
  noisy tenant delays everyone at its destination; 8 or 16, because the additional
  protection is small. The number is not a setting.
- Cost for the `daemon` collector with 40 tenants and almost no load, one run each:

  | Queues per destination | 1 | 4 | 8 | 16 |
  | --- | --- | --- | --- | --- |
  | Tenants sharing the noisy one's queue (calculated) | all | 1/4 | 1/8 | 1/16 |
  | Lines of configuration, 1 destination | 723 | 864 | 1020 | 1332 |
  | Lines, 20 destinations | 1578 | 4360 | 7480 | 13720 |
  | Memory (RSS), 5 destinations | 258 MiB | 272 MiB | 286 MiB | 301 MiB |
  | Memory (RSS), 20 destinations | 267 MiB | 289 MiB | 318 MiB | 368 MiB |

- Noisy tenant test: one tenant sends 10 MB/s, the backend accepts 4 MB/s of it. Median
  delay of a quiet tenant in another queue: at most 0.1 s with 4, 8 and 16 queues, for logs and
  metrics. With one queue 36 s for logs and 39 s for metrics, and about half of the items had
  not arrived when the test ended.
- The first hex digit of the tenant's MD5 still selects the queue, four digits each. The
  names `.0` to `.3` existed before, so the queues on disk with these names continue.
- Disk space with all queues full: 1102 MiB for a limit of 1000 MiB (container logs), and
  257 MiB for 200 MiB (`daemon`), because files grow in steps.
- Validated: render, permission and routing tests with the real 0.167.0 Collector; by hand,
  the change from 16 to 4 queues with logs waiting for 16 tenants: the logs in `.0` to `.3`
  arrived with the right tenant, the others stayed on disk. Not tested: the rollback that
  sends them, and more than one noisy tenant in a cluster.
