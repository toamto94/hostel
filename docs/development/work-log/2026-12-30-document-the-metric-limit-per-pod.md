# Document how to limit the metrics of one pod

- `docs/overload.md` now shows how to set `global.sample_limit` on the receiver
  `prometheus/pod_annotations`. Docs only.
- Why: in a test, an annotated pod with 300,000 series made the collector on its node refuse
  data for about a second per scrape, also kubelet metrics.
- Rejected: a new option in the chart, because the plain Collector setting already works
  through values. No default limit, because a pod above it loses all its metrics.
- Checked with `main` at `a380097`: the snippet adds only the limit to the rendered config.
- Checked in the 0.167.0 Collector with the rendered config, a fake Kubernetes API, one pod with
  300,000 series and one small pod, scraped every 5 seconds for 40 seconds, and the memory
  limiter set as for a 512 MiB pod:

  | | no limit | `sample_limit: 50000` |
  | --- | --- | --- |
  | refused data points | 1,500,049 | 0 |
  | successful scrapes of the small pod | 3 | 7 |
  | highest memory of the process | 845 MiB | 302 MiB |

  With the limit, `up` of the large pod is 0 and `scrape_samples_post_metric_relabeling` still
  shows 300,000.
- Not tested: in a cluster, and many large pods on one node.
