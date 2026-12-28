# kind test cluster

A local cluster to run the hostel chart against two Loki and two Mimir
endpoints and to check that each tenant's data only reaches its own backend.
For testing only: no logins, no persistent storage.

## Use

Needs Docker, [kind](https://kind.sigs.k8s.io) (validated with v0.33.0),
kubectl, Helm and Python 3. Give Docker at least 4 CPUs and 8 GB of memory.

```console
tests/kind/kind.sh up       # create everything (safe to re-run)
tests/kind/kind.sh verify   # 64 routing checks, exit code 1 on failure
tests/kind/kind.sh down     # delete the cluster
```

`up` runs `cluster`, `backends`, `hostel` and `workloads`; each also works on
its own. After changing the chart or `hostel-values.yaml`, run
`tests/kind/kind.sh hostel` (extra arguments go to `helm upgrade`).

Look around with `kubectl --context kind-hostel get pods -A`. Grafana with a
dashboard over all four endpoints is at <http://localhost:30300>, no login.

## What it contains

Three workers, each running pods of several tenants. Two probe pods per
namespace write a log line, expose a metric, and push a log and a metric over
OTLP. Each item carries the namespace it really comes from (`probe_ns`).

| Namespace | Loki and Mimir endpoint | `X-Scope-OrgID` |
| --- | --- | --- |
| `id001-shop-dev` | dev | `id001` |
| `id002-blog-dev` | dev | `id002` |
| `id001-shop-prod` | prod | `id001` |
| `id002-blog-prod` | prod | `id002` |
| `id003-lab-staging` (tenant without a destination) | none, dropped | |
| `shared-tools` and all other namespaces | prod | `platform` |

| Endpoint | URL on this machine |
| --- | --- |
| loki-dev | `http://localhost:30101` |
| loki-prod | `http://localhost:30102` |
| mimir-dev | `http://localhost:30201/prometheus` |
| mimir-prod | `http://localhost:30202/prometheus` |

```console
curl -G -H 'X-Scope-OrgID: id001' http://localhost:30201/prometheus/api/v1/query \
  --data-urlencode 'query=count by (namespace) (kube_pod_info)'
```

## Known failures

Found with this setup, not yet fixed (2026-12-28):

- **The chart needs cert-manager by default**, so a plain install fails without
  it. `hostel-values.yaml` uses a generated certificate instead.
