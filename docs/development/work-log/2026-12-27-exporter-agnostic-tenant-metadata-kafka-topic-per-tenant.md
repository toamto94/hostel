# Exporter-agnostic tenant metadata (Kafka topic per tenant)

- Question (Tom): does the design work for non-Loki backends, e.g. Kafka with
  a topic per tenant? Finding: routing is exporter-agnostic, but the chart
  injected `auth.authenticator` into every tenant exporter (invalid for Kafka)
  and tenant metadata only existed as internal header keys.
- Implemented `tenantMetadata` and per-exporter `tenantHeaders: false`
  (`_multitenant.tpl`, `collector.yaml` merged context, `values.yaml`,
  `values.schema.json`).
- Validation: `helm lint`; rendered configs pass `otelcol-contrib 0.167.0
  validate`. End to end with the 0.167.0 binary, an in-process Kafka broker
  (franz-go `kfake`) and an HTTP capture server: topics `logs-id001` (2 lines)
  and `logs-id002` (1 line) received exactly their tenant's logs; the HTTP
  exporter in the same destination got per-tenant requests with
  `X-Scope-OrgID` and no `topic` header; the prod namespace without
  destination reached neither. Render errors: Kafka with SASL `auth` and no
  opt-out (message suggests `tenantHeaders: false`), reserved
  `tenant_header_` prefix, unknown variable, invalid key (schema).
- Not covered: topic creation and ACLs are the Kafka operator's job; a WAL
  would also drop the metadata (only checked for header users).
