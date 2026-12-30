# Design

Why hostel works the way it does. How to use it: [chart README](../charts/hostel/README.md).
Exact rules for each kind of data: [Routing](routing.md).

## Goal

In a cluster that several teams share, each team should find its logs and metrics in its own
backend tenant, and never someone else's. The platform team gets the rest. Creating a tenant
should be a matter of creating a namespace.

hostel is a complete stack for this: it collects, adds Kubernetes metadata, routes and
exports. It does not install backends, dashboards or tenants. Traces are accepted, but not
routed by tenant yet.

## Overview

```text
each node
  logs collector     container log files ───────────┐
  daemon collector   scraped metrics, OTLP, events ─┤
                                                    ▼
                     add Kubernetes metadata, find the namespace
                                                    │
             ┌──────────────────────────────────────┴──────────┐
             ▼ namespace is that of a tenant                   ▼ all others
  one request per tenant, with its header            platform destination
             │
             ▼ first matching destination, else dropped and counted
  tenant exporters (4 queues per destination)
```

In the Collector's configuration, every `<signal>` (`metrics`, `logs`) has a pipeline
`<signal>/entry`. It decides once for each item which tenant it belongs to, and passes it on
to either `<signal>/platform` or `<signal>/tenant`. The latter passes it on to
`<signal>/tenant-<destination>` or to `<signal>/tenant-unmatched`.

## Decisions

### The namespace identifies the tenant

A pattern with named groups turns `id001-shop-dev-dc1` into variables (`tenant`, `env`,
`dc`). Headers and destinations are described with these variables, so hostel fits
different naming rules without code. Labels of the namespace can give the same variables
where names do not. The name wins, because it can never change. A label can, so an admission
policy limits who may set it. Without a pattern or label, the chart refuses to render platform
exporters, because they would receive the tenants' data.

### Tenants are data, not configuration

Changing the Collector's configuration restarts it on every node. So a tenant is never
part of the configuration: the `partitioning` processor splits data into one request per
tenant, and one exporter sends them all, each with its own header. New tenants work at once.

The Collector cannot build an endpoint from data. Destinations are therefore a fixed list,
which grows with environments and datacenters, not with tenants.

Rejected: one exporter per tenant, which restarts all collectors for every new tenant, and a
controller that generates the configuration of a central gateway, which adds a component and
restarts the gateway. A controller could still generate `tenantDestinations` later, if
endpoints must change at runtime.

### Tenant data never falls back to the platform

Tenant data without a destination is dropped, not sent to the platform backends. This includes
metrics about tenant workloads, such as CPU and restarts. The price is that the platform team
does not see the health of tenant pods in its own backend.

### Senders cannot choose their tenant

The namespace comes from the path of the log file, the scraped pod or the network connection,
never from what the sender claims. Data whose origin is unknown is dropped if it could belong
to a tenant. ServiceMonitors in tenant namespaces are not scraped, because their author can
rewrite every label.

This protects tenants from each other inside hostel. It does not replace a login at the
backend: whoever can reach the backend directly can send any header.

### Own processing runs after the tenant is fixed

Every destination can have `processors`. The chart owns all steps up to the split by tenant,
and these run after it, so they can change the data but not where it goes. Only processors
that pass each request on at once are allowed, because others lose the tenant. A pipeline
that would send routed data past the routing stops the installation. One general
mechanism replaces options for single cases. Details:
[Change data before it is sent](customize.md).

### Two collectors per node

Reading log files needs root, and logs come in bursts. The `logs` collector does only that,
so a burst cannot take memory from metrics, and `daemon` runs without root. The price is one
more pod per node.

There is no central gateway, so no single component that all data must pass. Each node
sends its own data.

### Prometheus names for infrastructure metrics

Metrics come from kube-state-metrics, node-exporter, the kubelet and cAdvisor, not from the
Collector's own receivers for the same data. Their names are stable and existing dashboards
and alerts use them, while the names of the OpenTelemetry receivers are still changing.

### Outages and noisy tenants

Data waits on the node's disk while an OTLP or Kafka backend is down. The OTLP exporters of
a destination have 4 queues, and a tenant always uses the same one, so a tenant that its
backend slows down delays only those that share its queue. More queues would protect a few
more tenants, but each one repeats the exporters in the configuration and costs memory. A
fixed number keeps new tenants free of configuration changes; one queue per tenant would not. Rate and series limits belong
in the backend, because the Collector has none per tenant. Details:
[Backend outages and overload](overload.md).

### Permissions follow from the configuration

The chart derives each collector's role from the components in its configuration. Nothing may
read Secrets. Details: [Permissions](permissions.md).

### A fork of opentelemetry-kube-stack

hostel starts from the upstream chart to reuse the operator, its custom resources and the
presets, and to be a full alternative to it. The tenant logic is in template files of its
own, and upstream files only call it, so that new upstream versions stay easy to merge.
How that works: [CONTRIBUTING.md](../CONTRIBUTING.md#upstream-updates).

## What has been tested

- **On every pull request:** rendering, and the routing with the real Collector, including
  attempts to write into another tenant.
- **On a kind cluster:** installation and 64 routing checks with Loki and Mimir, see
  [tests/kind](../tests/kind/README.md).
- **Briefly, by hand:** load and backend outages of about a minute.
- **Not yet:** production, long-lasting load, many tenants, managed clusters.

## Known limits

- Tenants on a node share the memory and CPU of its collectors.
- Scraped metrics about other namespaces are attributed by their `namespace` label. Other
  labels, such as `exported_namespace`, are not checked.
- The `partitioning` processor is alpha and needs Collector 0.164 or later.
- With tenants by label, a namespace without its label counts as a platform namespace.
- With tenants by label, collectors only start once they have read all namespaces from the
  Kubernetes API. Each collector watches them.
