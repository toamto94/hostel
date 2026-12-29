# Agent instructions

Instructions for AI coding agents working on this repository.

## Start here

1. Read [CONTRIBUTING.md](CONTRIBUTING.md): layout, tests, documentation, upstream updates and
   releases. Its rules apply to you, too.
2. Read [docs/design.md](docs/design.md): how hostel works and why.
3. Look through the newest files in `docs/development/work-log` (`ls -r`), and read those about
   the part you want to change.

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
- Write documentation for people. Keep `values.yaml` comments, the chart README and
  `docs/design.md` short, and put details where CONTRIBUTING.md says.
- Every change adds its own file to `docs/development/work-log`, with decisions and actual
  validation results. Never add to the file of another change, because that makes parallel
  pull requests conflict. Update `docs/design.md` only if the change makes it wrong.
- Do not start the `release` workflow without Tom's explicit go-ahead.
