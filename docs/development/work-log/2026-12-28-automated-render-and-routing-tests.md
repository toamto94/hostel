# Automated render and routing tests

- Added `tests/` (pytest) and `.github/workflows/tests.yaml`:
  - `test_render.py`: `ci/` samples and the README quick start render; defaults
    add no tenant pipelines; invalid values fail with the expected message;
    golden files of both collector configs (`tests/golden`).
  - `test_routing.py`: rendered configs pass `otelcol-contrib validate`, then run
    in the real Collector against a local HTTP backend. Every OTLP metric, OTLP
    log and container log line must arrive exactly once at the expected
    destination with the expected headers, or not at all.
- Validation: all tests pass locally with Helm 3.19.0 and otelcol-contrib
  0.167.0. Deliberately breaking the template (removing the `mt.*` cleanup, the
  platform label filter, partitioning, regex anchoring, or combining match
  variables with `or`) makes the routing tests fail in each case.
- Not covered: `k8s_attributes`, Kubernetes events, scraping, RBAC and the
  operator (need a cluster), `tenantMetadata`/Kafka delivery, and the known
  duplicate group name gap.
