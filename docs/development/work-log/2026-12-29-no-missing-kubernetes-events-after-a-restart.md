# No missing Kubernetes events after a restart

- Problem: one `daemon` collector holds the lease for Kubernetes events. The Collector does
  not release it on shutdown (0.167.0 and upstream `main`: no `ReleaseOnCancel`), so the next
  leader starts only when it expires (15 s, plus up to two retries of 2 to 4.4 s). Its watch then
  began with new events.
- Now the watch of a new leader starts with the events that still exist, and the new
  `filter/old-events` drops those older than 30 s. The age is the latest of
  `metadata.creationTimestamp`, `deprecatedLastTimestamp` and `series.lastObservedTime`,
  because a repeated event keeps its creation time. `MODIFIED` events are never dropped.
- `resource_version: "00"`: Kubernetes treats a watch from version 0 as "send the current
  state first". The receiver takes `"0"` as "not set", but passes `"00"` on, which the API
  server reads as 0. If a later version refuses it, the receiver falls back to a list and
  starts with new events, as before (read in the receiver source, not tested).
- Measured in kind (Kubernetes 1.37, 4 nodes) with the rendered `daemon` configuration, old
  and new side by side, one new event every 0.5 s, one run each:

  | Restart | Before | Now |
  | --- | --- | --- |
  | Leader pod deleted | 31 of 110 missed | none missed, 20 twice |
  | Leader pod killed (no grace period) | 29 of 100 missed | none missed, 21 twice |
  | Rolling restart of all collectors | 32 of 150 missed | none missed, 18 twice |

- Rejected:
  - `include_initial_state` or an extra `pull` object: they load all events of the cluster at
    once. With 20,000 events the process used 305 and 334 MB instead of 40 MB (limit of the
    pod: 512 MiB), so the new leader could run out of memory, and then the next one.
    With `"00"` it used 71 MB.
  - A shorter lease: leaves a gap, and more renewals can fail when the API server is slow.
  - Storing the last position (`storage`): it is local to the node, but the next leader is
    usually on another one.
  - A separate Deployment for events: overlaps on upgrades, but adds a collector.
- Remaining limits: duplicates from shortly before the restart; events are missed if nobody
  takes over for more than 30 s; if the clock of the leader's node is more than 30 s ahead,
  new events are dropped as old.
- Validated: render and routing tests, a new routing test for the filter with the real
  Collector, the measurements above. Not tested: a failing node, clusters with more than
  20,000 events, Kubernetes versions other than 1.37.
- Open: upstream could release the lease on shutdown, which would shorten the takeover.
