# Example alerts for split queues

- Tenant OTLP exporters now end in their queue (`.0` to `.f`), so the example alerts fire
  per queue: up to 16 per tenant destination and signal when a backend is down. The
  comments and the operations guide explain this and suggest grouping by `alertname`.
- Rejected: removing the suffix in the expressions. It narrows a loss down to the tenants
  of one queue, and `HostelQueueFilling` must look at each queue, because one full queue
  would disappear in the average of 16.
- The end-to-end test for refused data accepts any queue of the destination.
- Validated: the end-to-end tests in CI, which evaluate the expressions in Mimir. Not
  tested: the grouping in a real Alertmanager.
