# Contributing

How to change, test and release hostel. AI agents also read [AGENTS.md](AGENTS.md).

## Where things are

| Path | Content |
| --- | --- |
| `charts/hostel` | the chart, a fork of upstream `opentelemetry-kube-stack` |
| `charts/hostel/templates/_multitenant.tpl` | tenant routing |
| `charts/hostel/templates/_rbac.tpl` | roles of the collectors; extend it when a new component uses the Kubernetes API |
| `docs` | pages for users, and [design.md](docs/design.md) with the reasons behind the design |
| `docs/development/work-log` | one file per change with details and test results |
| `tests` | render and routing tests, `tests/kind` for a local cluster |

## Set up

```console
git branch upstream origin/upstream   # pristine upstream chart, used by the sync script
helm lint charts/hostel
```

Tools: Helm 3, [helm-docs](https://github.com/norwoodj/helm-docs), Python 3, and the
`otelcol-contrib` binary in the version of `defaultCRConfig.image` from the
[Collector releases](https://github.com/open-telemetry/opentelemetry-collector-releases/releases).

## Test

```console
pip install -r tests/requirements.txt
OTELCOL=/path/to/otelcol-contrib python -m pytest tests
```

- `tests/test_render.py` checks the output of `helm template`.
- `tests/test_routing.py` runs the rendered config in the real Collector (skipped without
  `OTELCOL`). Its OTLP tests need Linux, because each fake pod has its own loopback address.
- After an intended change to the generated Collector config, or an upstream sync,
  regenerate `tests/golden` with `UPDATE_GOLDEN=1` and review the diff.
- `tests/e2e` runs against the kind cluster in [tests/kind](tests/kind/README.md):
  `tests/kind/kind.sh up`, then `HOSTEL_E2E=1 python -m pytest tests/e2e`. Known chart bugs
  are marked `xfail`; remove the mark together with the fix.

Pull requests run the same commands.

To look at a config by hand, extract `spec.config` of an `OpenTelemetryCollector` from
`helm template`, replace `/var/run/secrets/kubernetes.io/serviceaccount` and
`/var/lib/otelcol` with local directories (the first with a stub `token` and `ca.crt`), set
`OTEL_K8S_NODE_NAME`, `OTEL_K8S_NODE_IP` and `K8S_NODE_NAME`, and run
`otelcol-contrib validate --config=file:<config>`.

## Change the chart

- **Keep the difference to upstream small.** Put tenant logic in `_multitenant.tpl` and let
  upstream files only call it. Keep the internal `opentelemetry-kube-stack.*` template names.
  `git diff upstream main` shows the complete difference.
- **License.** An upstream file you change for the first time needs the "Modified for
  hostel" comment at the top (see `templates/collector.yaml`). List newly bundled third-party
  components in both `NOTICE` files (repository root and `charts/hostel`).
- **New values** need an entry in `values.schema.json`. Make targeted changes, do not reformat
  the whole file.
- **The chart README is generated.** Edit `README.md.gotmpl` and the `# --` comments in
  `values.yaml`, then run
  `helm-docs --chart-search-root charts --chart-to-generate charts/hostel --skip-version-footer`.

## Write documentation

Write for a platform engineer who sees hostel for the first time.

| What | Where |
| --- | --- |
| First steps and an overview | chart README. Keep it short; details go in the pages below. |
| Installing, upgrading, tenants, missing data | `docs/operations.md` |
| Details of one topic | its page in `docs` |
| What users must do for a new version | `charts/hostel/UPGRADING.md` |
| Why something is built this way | `docs/design.md`, about two pages |
| Test results, rejected alternatives, open points | a new file in `docs/development/work-log` |
| What a setting does | one or two lines in `values.yaml` |

Every change adds its own file to the work log, see its
[rules](docs/development/work-log/README.md).

## Upstream updates

The `upstream` branch holds the pristine upstream chart at the same path, and `main` merges
it. Never edit files on `upstream` by hand. From a clean `main`:

```console
hack/sync-upstream.sh <upstream-chart-version>
git push origin main upstream
```

The script commits the release to `upstream`, merges it, rebuilds `Chart.yaml` and the chart
README, and stops at other conflicts. Then run the tests and review the change of the golden
files.

## Release

Only the maintainer decides on a release. Merging never publishes anything.

1. In a pull request, set `version` in `charts/hostel/Chart.yaml` (semantic versioning; before
   1.0 a breaking change raises the minor version), regenerate the chart README, update
   `VERSION` in `docs/operations.md` and complete `UPGRADING.md`.
2. After the merge, wait until `tests` and `e2e` have passed on `main`.
3. Start the `release` workflow on `main` (Actions > release > Run workflow) and enter the
   version. It pushes the chart to `oci://ghcr.io/toamto94/charts/hostel` and creates the tag
   `v<version>` with a GitHub release.

A published version is never replaced; publish a new one instead.
