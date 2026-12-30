# Drop pushed data of unknown senders

- Until now a sender without a known pod could name any namespace that is not a tenant. A new
  tenant pod is unknown for a moment, too. In a cluster test on `main` at 51b097f, 20 new pods
  that claimed `kube-system` got 19 of 200 log lines and a metric into the platform backend.
- Tom decided (2026-12-30) to drop such data by default. This replaces the rule of 2026-12-28.
- `platformDestination.trustedSenders` (user names, empty by default) accepts it again from
  senders that a receiver has authenticated with the `basic_auth` extension. Without it, the steps
  that handled the claims are not rendered, so the default configuration has four processors
  fewer.
- Rejected:
  - an on/off switch, because it would bring the gap back for new pods;
  - a list of trusted networks, which was the first version. In kind, a host-network pod
    reaches the collector with the address of the gateway of the pod network (10.244.0.1), both
    through the service and directly. The network to trust would be that of new tenant pods;
  - `bearertokenauth`: it does not tell the processors that a sender is authenticated (tried
    with 0.167.0), so they cannot tell the receivers apart;
  - waiting until the pod is known: `k8s_attributes` only waits at the start of the collector.
- Validated: render tests, and routing tests with the real Collector 0.167.0 and the example of
  docs/routing.md. New cluster test: 20 new tenant pods push at once and claim `kube-system`.
  The cluster tests run on the pull request.
- The new cluster test fails on `main` without this change, as it should.
- Found on the way: a push counts in `otelcol_receiver_refused_*` if its sender gives up or
  disappears before the answer (`context canceled` in `queue_batch`). So
  `HostelCollectorShortOfMemory` can also fire without a lack of memory. The first version of the
  new cluster test caused that on GitHub: its many pods gave up after 5 seconds. Reproduced in kind by
  pausing the node for 8 seconds; the new version causes no refused data then. The alert is
  unchanged.
