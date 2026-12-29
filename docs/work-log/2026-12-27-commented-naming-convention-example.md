# Commented naming-convention example

- Added a commented example to `values.yaml` for `idxxx-NAME-ENVIRONMENT-DATACENTER`
  (e.g. `id001-myns-dev-dc1`): selector with groups `tenant`, `env`, `dc` and one
  destination per env/datacenter pair. Verified by uncommenting it: `helm lint`
  passes and the render shows the four routes and endpoints.
- Open gap found: a regex that reuses a group name across alternatives
  (several naming conventions) compiles, but OTTL `ExtractPatterns` lets the
  last group of that name win, even when empty. The chart does not reject this
  yet; decide between failing on duplicate names or supporting them.
  (Rejected since 2026-12-29: `tenantNamespaceRegex` fails the render, covered by
  `tests/test_render.py`; render and routing tests pass.)
