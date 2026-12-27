# multi-tenant-telemetry
A telemetry stack for multi tenant k8s clusters

The goal is an out-of-the-box Kubernetes logs and metrics pipeline: collect raw
telemetry, enrich it with trusted tenant identity, process it, and export it to
the correct tenant backend.

See [the implementation work log](docs/multi-tenant-work-log.md) for current
status, decisions, open questions, and the exact point to resume after a break.
The chart is not yet configured for multi-tenant routing.
