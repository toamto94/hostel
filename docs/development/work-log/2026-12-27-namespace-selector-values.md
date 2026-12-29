# Namespace selector values

- Added `tenantNamespaceSelector` to
  `charts/hostel/values.yaml` with `matchType` (`prefix` or
  `regex`) and an empty-by-default `pattern`.
- Distinguished namespace classification from tenant identity and routing.
- The empty pattern disables selection; the chart does not consume this value
  yet.
- `helm lint` passed; `helm template` rendered with `matchType=regex` and a
  regex pattern. The current templates do not yet consume the selector, so
  this confirms values are accepted, not matching behavior.
- Resume by implementing template/collector handling, regex validation, and
  matching semantics.
