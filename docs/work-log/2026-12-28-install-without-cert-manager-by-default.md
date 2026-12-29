# Install without cert-manager by default

- Decision (Tom): the README quick start must work on a cluster without
  cert-manager. `opentelemetry-operator.admissionWebhooks.certManager.enabled`
  is now `false`, so Helm generates a self-signed webhook certificate.
- Validated on an empty kind cluster (Kubernetes 1.37.0, Helm 4.3): the quick
  start installs, the webhook rejects an invalid collector, and an upgrade
  renews the certificate. After an upgrade the webhook was inactive for about
  90 s, until the operator loaded the new certificate; `failurePolicy: Ignore`
  admits resources unchecked meanwhile. A collector change made in that window
  still rolled out, and 64 of 64 routing checks passed.
- With `certManager.enabled: true` the default render is identical to before.
  Not installed with a real cert-manager.
- Trade-off: the certificate expires after 365 days without a `helm upgrade`.
  Tools that render with `helm template` get a new certificate every time.
