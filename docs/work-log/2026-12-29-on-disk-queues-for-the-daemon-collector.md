# On-disk queues for the daemon collector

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
