# Separate job name for cAdvisor

- The `cadvisor` preset now scrapes with job `cadvisor` instead of `kubelet`, a
  one-word change in the upstream file `templates/_config.tpl`. Requested by Tom
  after Mimir rejected `target_info` samples in a kind cluster.
- Cause: the kubelet and cAdvisor receivers shared job and instance, and Mimir
  builds one `target_info` series per job and instance. The late sample of a slow
  scrape was out of order. Measurements were not affected: the two endpoints have
  no metric in common except the series added to every scrape (`up`, `scrape_*`),
  which the `metrics_path` label of the kubelet job kept apart.
- `cadvisor` is the default `cadvisorSelector` of kubernetes-mixin. Breaking for
  dashboards and alerts that select container metrics with `job="kubelet"`.
- Validated: render and routing tests (41 passed; the 3 end-to-end tests were not
  run locally). Old and new config side by side for 60 s in the real 0.167.0
  Collector, sending to Mimir 3.2.7, with a stand-in kubelet, random cAdvisor
  delays, 2 s scrapes and 200 ms batches to provoke the error: 10 `target_info`
  samples rejected before, none after. Not run with the change in a cluster.
