# Change data before it is sent

For example, send only some metrics, or bring logs into a schema of your own.

Every destination can have `processors` next to its `exporters`: normal
[Collector processors](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/processor),
defined once in `defaultCRConfig.config.processors` and listed by name per signal. This
example sends only a fixed list of metrics, and tenant logs in a schema of your own to
one Kafka topic per tenant:

```yaml
platformDestination:
  processors: {metrics: [filter/allowlist]}
  exporters:
    metrics: [{name: central, type: otlp_http, endpoint: https://mimir-platform.example.com/otlp}]
tenantMetadata:
  topic: "logs-{tenant}"
tenantDestinations:
  - name: dev
    match: {env: dev}
    processors: {metrics: [filter/allowlist], logs: [transform/tenant-schema]}
    exporters:
      metrics: [{name: mimir, type: otlp_http, endpoint: https://mimir-dev.example.com/otlp}]
      logs:
        - name: kafka
          type: kafka
          config:
            brokers: [kafka.example.com:9092]
            logs: {topic_from_metadata_key: topic, encoding: raw}

defaultCRConfig:
  config:
    processors:
      filter/allowlist:
        metric_conditions:
          - context: metric
            conditions:
              - 'not ContainsValue(["up", "http_requests_total"], metric.name) and not IsMatch(metric.name, "^otelcol_")'
      transform/tenant-schema:
        error_mode: ignore
        log_statements:
          - context: log
            statements:
              - set(log.cache["message"], log.body)
              - set(log.cache["tenant"], log.attributes["hostel.tenant"])
              - set(log.cache["namespace"], resource.attributes["k8s.namespace.name"])
              - set(log.body, log.cache)
```

- **The tenant is already fixed** when these processors run. They can change or delete
  every attribute, also the namespace, and the data still goes to the same tenant.
- **Tenant attributes:** at tenant destinations, `hostel.tenant`, `hostel.namespace` and
  `hostel.<group>` for each named group are attributes of the log record or data point.
  They are removed before the data is sent.
- **Metric lists:** a histogram is one metric, so list it without `_bucket`, `_sum` and
  `_count`. The example keeps `otelcol_*`, because the
  [alerts for lost data](overload.md#alerts-for-lost-data) need them. A destination without the
  filter sends everything.
  Mimir also creates `target_info` itself, from the attributes of the source.
- **Formats:** all exporters of a destination and signal get the same data. `encoding: raw`
  writes the log body as it is, here JSON.
- **Data that cannot be converted:** always set `error_mode: ignore` for `transform`. Such a
  record is then sent as far as it was changed, and the error is in the collector's log.
  With `propagate`, one bad record blocks or loses other logs of the same batch, also those of
  other tenants. For masking, see [Mask personal data](#mask-personal-data).
- **Allowed types:** `attributes`, `filter`, `groupbyattrs`, `metrics_transform`,
  `probabilistic_sampler`, `redaction`, `resource`, `transform` and `unroll`. Others, such
  as `batch`, could hold data back and lose its tenant.

### Mask personal data

A statement that fails is skipped with `error_mode: ignore`, and **the log is then sent
unmasked**. `propagate` is no way out, because it can lose the whole batch. Write the
statements so that a failure removes the value instead:

```yaml
defaultCRConfig:
  config:
    processors:
      transform/mask:
        error_mode: ignore
        log_statements:
          - context: log
            statements:
              # Text: replace_pattern does nothing if the body is not text, so convert it first.
              - set(log.body, String(log.body)) where not IsString(log.body)
              - replace_pattern(log.body, "[^ \"@]+@[^ \"]+", "***")
              # Attribute: calculate the hash, delete the original, then write the hash.
              - set(log.cache["email"], SHA256(log.attributes["email"])) where log.attributes["email"] != nil
              - delete_key(log.attributes, "email")
              - set(log.attributes["email"], log.cache["email"]) where log.cache["email"] != nil
```

- List the processor under `processors.logs` of **every** destination, also of
  `platformDestination`.
- The pattern is only an example. Test yours with real log lines.
- The queue on disk holds masked logs. But the file with the read positions, in
  `/var/lib/otelcol` on the node, holds the unmasked start of each log file, as do the log
  files themselves.

Processors in the pipelines of `collectors.<name>.config` still work and see the data of
all namespaces. They run after the tenant is known, too, but before the data is split.

## Data that belongs to no namespace

Data that has its own source and target, such as the audit log of the API server, needs
no routing. Add a collector of its own for it under `collectors`, with its own receiver,
processors and exporter.
