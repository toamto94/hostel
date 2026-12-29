# Easier first steps

- Why: an outside review found that the chart README explained edge cases before the quick
  start, that `helm install` ended with the upstream chart's text and six deprecation
  warnings, and that `design.md` was long and out of date.
- **README:** starts with what hostel is, that nobody needs the upstream chart next to it, and
  the quick start. The reference parts moved to `docs/routing.md`, `docs/metrics.md`,
  `docs/customize.md`, `docs/overload.md` and `docs/permissions.md`; nothing was left out on purpose.
- **Install message:** names the destinations, the OTLP endpoints and the next steps, and says
  so if no destination is configured.
- **Deprecation warnings:** all six came from the name `resourcedetection/env` in the chart's
  `daemon` and `logs` defaults. The check now skips this name for these two collectors.
  Rejected: renaming it in the defaults. Settings that users have under the old name would be
  ignored without a message, because the new name wins if both exist, and
  `rewriteDeprecatedComponentNames: false` would no longer match the defaults. Someone who
  uses the old name for `daemon` or `logs` gets no warning now, but it keeps working.
- **`design.md`:** about two pages with the decisions and their reasons. Phases, open
  questions of the first days and source evidence are gone; the old text is in
  [commit 200a47f](https://github.com/toamto94/hostel/blob/200a47f/docs/design.md).
  Instructions for contributors are now in `CONTRIBUTING.md`, and `AGENTS.md` only has what
  concerns agents.
- **Work log:** moved from `docs/work-log` to `docs/development/work-log`. A pointer stays at
  the old place, because the README of 0.2.0 links to it.
- Validated: render tests, among them three new ones for the install message, and routing
  tests with the real 0.167.0 Collector; all links between the files. The generated Collector
  configuration is unchanged.
