<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo/hostel-logo-dark.svg">
    <img src="docs/logo/hostel-logo-light.svg" alt="hostel" height="90">
  </picture>
</h1>

Logs and metrics for Kubernetes clusters that several teams share. hostel collects them on
every node and sends each tenant's data to that tenant's backend, and everything else to
the platform team's. Tenants are recognized by the names of their namespaces, so a new
tenant needs no configuration change.

**You don't need the upstream chart next to it.** hostel is a full alternative to
[opentelemetry-kube-stack](https://github.com/open-telemetry/opentelemetry-helm-charts/tree/main/charts/opentelemetry-kube-stack)
for multi-tenant clusters: a fork that installs the same parts and adds the tenant routing.

hostel is in early development (0.x) and not yet proven in production.

**[Start with the quick start](charts/hostel/README.md#quick-start)**

## Documentation

| Page | For |
| --- | --- |
| [Chart README](charts/hostel/README.md) | quick start, how it works, all settings |
| [Install and operate](docs/operations.md) | installing, upgrading, adding tenants, finding missing data |
| [Routing](docs/routing.md) | which tenant data belongs to, and when it is dropped |
| [Scrape more metrics](docs/metrics.md) | ServiceMonitors and your own scrape jobs |
| [Change data before it is sent](docs/customize.md) | filters, metric lists, your own log schema |
| [Backend outages and overload](docs/overload.md) | queues, limits, noisy tenants |
| [Permissions](docs/permissions.md) | what the collectors may read |
| [Design](docs/design.md) | why it is built this way |

To try it on your own machine, use the [kind test cluster](tests/kind/README.md). To change
hostel, read [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[Apache-2.0](LICENSE), like the upstream chart. [NOTICE](NOTICE) lists the
upstream projects hostel is based on and the components it bundles.
