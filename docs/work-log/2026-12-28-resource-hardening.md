# Resource hardening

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
