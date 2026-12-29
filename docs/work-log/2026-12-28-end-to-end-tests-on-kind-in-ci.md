# End-to-end tests on kind in CI

- `tests/e2e/test_cluster.py` and `.github/workflows/e2e.yaml` create the
  `tests/kind` cluster and check that every probe signal reaches only its own
  backend, and that a tenant namespace added at runtime is routed without
  restarting a collector. Both pass on GitHub Actions (about 5 minutes).
- Known failures, marked `xfail`:
  - The first OTLP push of a new pod reaches the platform org. The collector's
    `OTEL_RESOURCE_ATTRIBUTES` carries its own namespace, which
    `resource_detection/env` adds to data that has none. Data without any
    namespace also goes to the platform exporters, so the fix must decide what
    happens to pushed data that cannot be attributed.
  - `prometheus/pod_annotations` sets an empty `job` for pods without an
    `app.kubernetes.io/name` label, so all their scraped metrics are lost.
- Not covered: Kubernetes events, backend outages, load, and OTLP senders that
  claim another pod's identity.
