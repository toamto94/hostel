# Generic tenant model, step 1

- Replaced `tenantExporters`/`tenantHeader` (unreleased, no alias) with
  `tenantHeaders` (header -> template, default `X-Scope-OrgID: "{tenant}"`)
  and `tenantDestinations` (`name`, `match`, `exporters`).
- Pipelines: `metrics/tenant` (adds `mt.ns`, `mt.tenant`, `mt.g.<group>`
  data point attributes; resource namespace wins; inbound `mt.*` removed;
  filters non-tenant; batches) -> `routing/tenant` connector (datapoint
  context, first match, `error_mode: ignore`) -> `metrics/tenant-<name>`
  (`partitioning/tenant` with one key per header, `transform/tenant_cleanup`,
  exporters `<type>/tenant-<name>-<exporter>` with `headers_setter/tenant`)
  or `metrics/tenant-unmatched` (`debug/tenant-unmatched`, sampled). Header
  templates compile to OTTL `Concat`. Exporter `sending_queue.batch` is
  partitioned by all header keys. Without `tenantHeaders`, no header
  extension or partitioning is added.
- Render fails for: unknown variables in headers or `match`, header templates
  without variables, reserved group name `namespace`, duplicate or invalid
  destination names, empty exporter lists, `auth`/`wal` with headers.
- Validation (otelcol-contrib 0.167.0, local): `helm lint`; full rendered
  config passes `validate`; default render identical to the previous commit.
  End to end with pattern
  `(?P<tenant>t[0-9]{5})-.+-(?P<env>[a-z]+)-(?P<dc>[a-z]+)`, headers
  `X-Scope-OrgID: "{tenant}"` and `X-Env-Dc: "{env}/{dc}"`, destinations
  `acc-eu1` (`env: acc, dc: eu1`) and `prd` (`env: [prd, prod]`):
  `t00010-tom-acc-eu1`, `t00010-x-acc-eu1` -> acc-eu1 with `t00010`;
  `t00020-a-acc-eu1` -> acc-eu1 with `t00020` in separate requests;
  `t00010-tom-prd-eu2` -> prd with `prd/eu2`; a `t00020-b-prd-eu1` workload
  labelling `namespace=t00010-tom-acc-eu1` with spoofed `mt.*` -> prd as
  `t00020`; `t00030-a-tst-eu1` -> unmatched debug exporter only;
  `kube-system` and node series -> platform only; no `mt.*` attributes
  exported; no request mixed tenants; no collector errors.
- Notes: header templates contain braces, so set them in values files (Helm
  `--set` parses `{x}` as a list). Namespaces that do not fully match the
  selector are not tenant namespaces and go to the platform backend; keep
  the selector broad and use destinations plus the unmatched counter to
  catch unknown environments.
