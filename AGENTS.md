# Agent instructions

Instructions for AI coding agents (and humans) working on this repository.

## Start here

1. Read `docs/multi-tenant-work-log.md`, section "Resume here": current state,
   next action, open gaps and decisions waiting for the maintainer.
2. Read the sections it points to before changing anything.

## Project principles

- Generic, standalone open source project. Base design decisions on current
  best practices and upstream evidence, not on any existing in-house setup.
- The repository is public. Never commit names, identifiers, endpoints or code
  of any company-internal setup, nor credentials or real tenant telemetry.
  Describe reference designs generically.

## Working agreements with the maintainer (Tom)

- Act as a senior platform engineer (observability, multi-tenant Kubernetes).
- Question suggestions and implement only what makes sense; say so when a
  request has a better alternative.
- Ask before design decisions that change the values interface or topology.
  Explain the approach briefly before larger changes.
- Verify claims with tools or sources (collector source, rendered output,
  real binaries) before stating them; say clearly what is untested.
- Keep `values.yaml` comments slim; put details in the work log.
- After each meaningful step: update the work log ("Resume here", decisions,
  session history with actual validation results), then commit.

## Repository layout and fork rules

- `charts/multi-tenant-kube-stack`: fork of upstream `opentelemetry-kube-stack`
  (upstream version in `Chart.yaml` annotations).
- Fork logic lives in `templates/_multitenant.tpl`; upstream files carry only
  call sites (`templates/_config.tpl`, `templates/collector.yaml`). Keep the
  internal `opentelemetry-kube-stack.*` template names.
- Do not edit the generated chart `README.md`; document behaviour in
  `values.yaml` (slim) and the work log.
- New values need `values.schema.json` entries; edit the schema with targeted
  changes (do not reformat the whole file).
- `git diff upstream main` shows the complete fork delta.

## Setup after cloning

```console
git branch upstream origin/upstream   # pristine upstream chart, used by the sync script
helm lint charts/multi-tenant-kube-stack
```

Tools: Helm 3, Python 3 with PyYAML (ad hoc render checks), optionally Go
(in-process Kafka broker for tests), and the `otelcol-contrib` release binary
matching `defaultCRConfig.image` for config validation. See "Local validation
recipe" in the work log.

## Upstream updates

Run `hack/sync-upstream.sh <upstream-chart-version>` from a clean `main`,
then push both branches: `git push origin main upstream`.
