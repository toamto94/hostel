# Scrape more metrics

Metrics of the nodes, of Kubernetes objects and of annotated pods are collected by default.
This page is about apps with a ServiceMonitor and about your own scrape jobs.

## Platform apps with a ServiceMonitor

hostel scrapes pods with the annotation `prometheus.io/scrape: "true"`. For
apps that bring a ServiceMonitor instead, such as cert-manager, switch on:

```yaml
platformMonitors:
  enabled: true
  label: hostel.io/scrape=platform
```

The team running the app then only sets the label on its ServiceMonitor, and
the metrics go to `platformDestination`. For cert-manager's Helm chart:

```yaml
prometheus:
  servicemonitor:
    enabled: true
    labels: {hostel.io/scrape: platform}
```

- The label works in every namespace that `tenantNamespaceSelector` does not
  match. In tenant namespaces an admission policy rejects it, and labelled
  monitors that existed before are not scraped.
- Only ServiceMonitors are picked up, not PodMonitors, Probes or ScrapeConfigs.
- ServiceMonitors that read credentials or certificates from files
  (`bearerTokenFile`, `caFile`) are ignored, because these files belong to the
  collector. ServiceMonitors with credentials from a Secret do not work, because
  the target allocator may not read Secrets. It logs a "secrets is forbidden"
  error from time to time, which is harmless.
- Pods on nodes without a `daemon` collector (nodes with a taint other than the control
  plane's) are not scraped.
- Requires Kubernetes 1.30 or later. Further settings of the target allocator go
  in `collectors.daemon.targetAllocator`.

Metrics with a `namespace` label that names a tenant are dropped, see
[Own scrape jobs](#own-scrape-jobs).

## Own scrape jobs

You can add Prometheus receivers in `collectors.daemon.config`, or configure
`collectors.daemon.targetAllocator` to read monitors. Their metrics go to the
namespace of the scraped pod:

- If the pod is in a platform namespace, or its namespace is unknown (e.g.
  `static_configs`), a series whose `namespace` label names a tenant is dropped.
  Otherwise any such app could write into a tenant's backend.
- For a job that is meant to report on tenants, such as your own kube-state-metrics or
  cAdvisor job, list its receiver. Then its `namespace` label selects the tenant:

  ```yaml
  collectors:
    daemon:
      presets:
        tenantMetrics:
          trustedReceivers: [prometheus/my-ksm]
  ```

  Give it a receiver of its own. The receiver `prometheus` also holds the targets of the
  target allocator. The built-in jobs need no entry.
- Monitors in tenant namespaces are never scraped, because their author can rewrite all
  labels. Tenants annotate their pods with `prometheus.io/scrape: "true"` instead.
- Labels that start with `k8s.` are removed.
