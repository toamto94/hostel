# Public push, rename to hostel, chart README

- Pushed to GitHub after rewriting the unpushed history so it contains no
  references to company-internal setups (work log text, example
  identifiers, two commit messages); the two existing GitHub commits and the
  `upstream` branch kept their hashes (fast-forward push). Added the
  public-repository rule to "Read this document first" and `AGENTS.md`.
- Added `AGENTS.md` (agent instructions, working agreements, clone setup) for
  continuing on another machine with another agent.
- Final name `hostel` (Tom): repository `github.com/toamto94/hostel`, chart
  `charts/hostel` (moved on `upstream` first, then merged: pure rename), chart
  name `hostel`; Chart.yaml `home`/`sources` point to the repository. Name
  check: no Artifact Hub package `hostel`, no related GitHub project.
- Chart README is now fork-owned: `README.md.gotmpl` (status, how it works,
  quick start, limitations) rendered by helm-docs with the values table. The
  quick-start values render and both collector configs pass
  `otelcol-contrib 0.167.0 validate`.
- `hack/sync-upstream.sh` keeps fork `home`/`sources` and restores and
  regenerates the README. Tested in throwaway clones: no-op sync to 0.29.1
  (up to date, clean) and a merge to 0.29.0 (Chart.yaml and README conflicts
  resolved automatically, fork fields kept, `upstream-version` updated).
