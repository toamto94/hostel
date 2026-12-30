# Document forged data in the platform backend

- Known consequence of a rule that stays unchanged here: senders without a known pod may push
  data for namespaces that are not tenant namespaces. A new tenant pod is such a sender until
  the collector knows it.
- Found with `main` at `51b097f` in a kind cluster: a tenant pod pushed 200 log lines that
  claimed `kube-system` right after its start. 19 of them and a forged metric arrived in the
  platform tenant. With the namespace of another tenant, nothing arrived.
- Now described in `docs/routing.md`. Docs only, no tests run for this change.
