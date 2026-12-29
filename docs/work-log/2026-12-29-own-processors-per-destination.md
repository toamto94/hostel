# Own processors per destination

## Why

Users with strict rules (tenant logs in a schema of their own, a fixed list of metrics,
audit logs in a separate Kafka topic) could do all of it through the values, but only by
adding processors to a collector's whole pipeline list. That was unsafe, reproduced on
0.2.0:

- A processor before the tenant check that renamed or deleted `k8s.namespace.name` sent
  tenant logs to the platform backend, without any error. The same happened when the list
  had no `queue_batch`, before which the check was inserted.
- An own pipeline with the receiver `otlp` got the data of all tenants.

## What changed

- **One new key:** `processors.<signal>` next to `exporters` in every destination. It lists
  names of normal Collector processors from `defaultCRConfig.config.processors`. Log schemas,
  metric lists and dropping misspelled namespaces are uses of it, not features.
- **`platformExporters` became `platformDestination.exporters`**, so that platform and tenant
  destinations look the same. Old values fail with an error. Empty defaults of 0.2.0 are
  accepted, because `helm upgrade --reuse-values` passes them.
- **`nearMiss.action` is removed.** `drop` is a `filter` in `platformDestination.processors`
  now. The report comes from data before that filter.
- **The tenant check runs right after `k8s_attributes`**, not before `queue_batch`, so
  processors in a collector's own list cannot hide the tenant either.
- **Pipelines that bypass the routing fail** the render: an own metrics or logs pipeline with
  a routed receiver and an exporter other than `debug`.
- **`mt.*` attributes are now `hostel.*`**, because own processors may read them.
- **Kafka has the disk queue** of the OTLP exporters and no longer needs
  `tenantHeaders: false`. It has one queue per destination, not 16.

Without own processors the rendered pipelines differ only in the position of the tenant
check and the attribute names.

## Rejected

- Options per use case (`metricAllowlist`, `logSchema`): each new wish would need another one.
- Definitions inside the destination: the same filter would be repeated for each one.
- Any processor type: `batch` and `log_dedup` after the split lost all tenant logs, because
  they drop the request metadata with the tenant. Only types that pass each request on are
  allowed.
- An option for audit logs: they have their own source and target and need no routing. A
  collector of its own is enough.
- A gateway for the processing: another component to operate. It is worth it when the
  processing is too heavy for the nodes or Kafka gets too many connections.
- Accepting both the old and the new name of `platformExporters`: two ways to say the same,
  and the merge order would be unclear.

## Validated

- Render and routing tests with the real Collector 0.167.0 (148 passed), including: a
  processor that deletes the namespace cannot redirect data, the README example is valid,
  old values fail.
- kind cluster (Kubernetes 1.37, Kafka 4.1.0, API server with an audit log), with a schema
  and a metric list per destination and an audit collector:
  - `verify.py` passed all 64 routing checks; tenant logs were in one topic per tenant in the
    given schema, and Mimir held only the listed metrics (and `target_info`).
  - Audit events arrived in their own topic in their own schema.
  - Kafka was down for 45 seconds and came back empty, then the `logs` collectors were
    restarted: all 90 container log lines of one tenant arrived, as many as in Loki.
- Upgrade in kind from 0.2.0: old values and `--reuse-values` are refused with the message
  above, with the renamed key it works.
- The end-to-end tests of the repository in the same cluster: 9 of 10 passed in
  the first run, which started right after the upgrade. `test_data_names_its_own_pod` found no
  Kubernetes events, because the next collector had not taken over reading them yet (a known
  gap, not caused by this change). It passed when repeated.

## Findings

- With `error_mode: propagate`, a log line that `ParseJSON` cannot read also takes other logs
  of the same batch with it. The documentation therefore uses `ignore`.
- A Kafka topic that is deleted and created again gets a new ID. A running Collector 0.167.0
  keeps failing with `UNKNOWN_TOPIC_ID`; the logs wait on disk and are sent after a restart.
- Mimir creates `target_info` itself, also if the metric list does not contain it.

## Not tested

- Load, and the CPU cost of large schemas.
- A Kafka outage for the `daemon` collector (pushed logs, events, metrics).
- Kafka with TLS or SASL, and with more than one broker.
- Audit logs of managed clusters, which offer no log file.

## Open

- Own processors apply to a whole signal of a destination. Two formats for the same tenants
  need two destinations, but a tenant goes to the first match only.
