# Chart rename and upstream sync

- Verified the original import (`6980a56`) is byte-identical to upstream
  `opentelemetry-kube-stack` 0.29.1 from `helm pull`.
- Created branch `upstream` from it: dropped the redundant packaged `.tgz` and
  moved the chart to `charts/multi-tenant-kube-stack` (pure rename), then
  merged into `main`.
- Renamed the chart to `multi-tenant-kube-stack`, version `0.1.0`, new
  description, upstream annotations. Moved fork templates from `_config.tpl`
  to `templates/_multitenant.tpl`.
- Render with platform values is identical before and after the rename once
  chart name/version strings are normalized; `helm lint` passes.
- Added `hack/sync-upstream.sh`. Tested in throwaway clones (0.29.1 is the
  latest upstream release, so 0.29.0 was used to force real changes):
  no-op sync exits cleanly; a sync with changes merges, rebuilds `Chart.yaml`,
  lints, commits, and the platform pipeline still renders; a deliberate
  conflicting fork edit stops the script with only `values.yaml` listed.
- Commits: `ab48df3` (multi-tenant work), `3021a8c` (relocation merge),
  `c1fdc36` (rename and sync script), plus the follow-up script fixes.
- Not pushed; the `upstream` branch exists only locally until pushed.
- Maintainer set to Tom. The sync script now also preserves `maintainers`;
  verified that a no-op sync reproduces `Chart.yaml` exactly and a 0.29.0 sync
  changes only the `upstream-version` annotation.
