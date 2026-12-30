# Drop pushed data of unknown senders

- Until now a sender without a known pod could name any namespace that is not a tenant. A new
  tenant pod is unknown for a moment, too. In a cluster test on `main` at 51b097f, 20 new pods
  that claimed `kube-system` got 19 of 200 log lines and a metric into the platform backend.
- Tom decided (2026-12-30) to drop such data by default. This replaces the rule of 2026-12-28.
- `platformDestination.trustedSenders` (networks, empty by default) accepts it again. Without
  it, the steps that handled the claims are not rendered, so the default configuration has
  four processors fewer.
- Rejected:
  - an on/off switch, because it would bring the gap back for new pods. An address tells
    host-network pods and outside senders from new pods;
  - waiting until the pod is known: `k8s_attributes` only waits at the start of the collector.
- Not covered: a tenant pod with host network can forge platform data if the network of the
  nodes is listed. Documented, with Pod Security Admission as the remedy.
- Validated: render tests, and routing tests with the real Collector 0.167.0, with and
  without trusted networks. New cluster test (runs on the pull request): 20 new tenant pods
  push at once and claim `kube-system`.
