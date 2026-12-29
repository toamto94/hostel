<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo/hostel-logo-dark.svg">
    <img src="docs/logo/hostel-logo-light.svg" alt="hostel" height="90">
  </picture>
</h1>

A telemetry stack for multi tenant k8s clusters

The goal is an out-of-the-box Kubernetes logs and metrics pipeline: collect raw
telemetry, enrich it with trusted tenant identity, process it, and export it to
the correct tenant backend.

See [the implementation work log](docs/multi-tenant-work-log.md) for current
status, decisions, open questions, and the exact point to resume after a break.
Usage, quick start and current status: [chart README](charts/hostel/README.md).
Installing, adding and removing tenants, troubleshooting:
[Install and operate hostel](docs/operations.md).
Contributors and AI agents: start with [AGENTS.md](AGENTS.md).

The chart lives in `charts/hostel`. It is a fork of the
upstream `opentelemetry-kube-stack` chart; the pristine upstream chart is kept
on the `upstream` branch. To update to a new upstream release, run from a
clean `main`:

```console
hack/sync-upstream.sh <upstream-chart-version>
```

After cloning, create the local branch first (`git branch upstream origin/upstream`)
and push both branches after a sync (`git push origin main upstream`).

Metrics and logs are routed to platform and tenant backends; tenant namespaces are described with named regex groups that drive request headers and destinations, with exporters per signal; tenant request metadata also supports metadata-driven exporters such as Kafka (topic per tenant). Container log files are read by a dedicated `logs` daemonset.

## License

[Apache-2.0](LICENSE), like the upstream chart. [NOTICE](NOTICE) lists the
upstream projects hostel is based on and the components it bundles.
