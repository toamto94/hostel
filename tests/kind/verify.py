#!/usr/bin/env python3
"""Checks tenant routing in the kind test cluster (standard library only).

Asks every endpoint, for every org, which namespaces it holds data from and
compares that with what hostel-values.yaml should produce. Missing data is
retried until the timeout; data in the wrong place is reported at the end.
"""
import argparse
import json
import re
import time
import urllib.parse
import urllib.request

ENDPOINTS = {
    ("loki", "dev"): "http://127.0.0.1:30101/loki",
    ("loki", "prod"): "http://127.0.0.1:30102/loki",
    ("mimir", "dev"): "http://127.0.0.1:30201/prometheus",
    ("mimir", "prod"): "http://127.0.0.1:30202/prometheus",
}
ORGS = ["id001", "id002", "id003", "acme", "platform"]
# (env, org) -> namespaces with probe pods. Every other pair must be empty.
EXPECTED = {
    ("dev", "id001"): {"id001-shop-dev"},
    ("dev", "id002"): {"id002-blog-dev"},
    ("dev", "acme"): {"orders"},
    ("prod", "id001"): {"id001-shop-prod"},
    ("prod", "id002"): {"id002-blog-prod"},
    ("prod", "platform"): {"shared-tools"},
}
TENANT = re.compile(r"id[0-9]{3}-.+-(dev|prod|staging)|orders")
STREAMS = '{service_name=~".+"}'


def probe_logs(source):
    pattern = f"source={source} probe_ns=(?P<probe_ns>[a-z0-9-]+)"
    return (f'sum by (probe_ns) (count_over_time({STREAMS} |= "hostel-probe" '
            f"| regexp `{pattern}` | probe_ns != `` [$window]))")


# name, backend, label holding the namespace, query, exact. `$window` is replaced
# by the time range to look at.
# exact=True: only probe namespaces may appear. exact=False: the platform org
# also holds other namespaces, but never a tenant one.
CHECKS = [
    ("container logs", "loki", "probe_ns", probe_logs("stdout"), True),
    ("pushed OTLP logs", "loki", "probe_ns", probe_logs("otlp"), True),
    ("all logs", "loki", "k8s_namespace_name",
     f"sum by (k8s_namespace_name) (count_over_time({STREAMS}[$window]))", False),
    ("scraped pod metrics", "mimir", "probe_ns",
     "count by (probe_ns) (last_over_time(hostel_probe_scraped[$window]))", True),
    ("pushed OTLP metrics", "mimir", "probe_ns",
     "count by (probe_ns) (last_over_time(hostel_probe_pushed[$window]))", True),
    ("cAdvisor metrics", "mimir", "namespace",
     'count by (namespace) (last_over_time(container_memory_working_set_bytes{namespace!=""}[$window]))', False),
    ("kube-state-metrics", "mimir", "namespace",
     "count by (namespace) (last_over_time(kube_pod_info[$window]))", False),
    ("all metrics", "mimir", "namespace",
     'count by (namespace) (last_over_time({__name__=~".+", namespace!=""}[$window]))', False),
]

# The endpoints are local: ignore any configured HTTP proxy.
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def namespaces(backend, env, org, label, query, window="5m"):
    query = query.replace("$window", window)
    url = f"{ENDPOINTS[backend, env]}/api/v1/query?" + urllib.parse.urlencode({"query": query})
    request = urllib.request.Request(url, headers={"X-Scope-OrgID": org})
    with opener.open(request, timeout=20) as response:
        result = json.load(response)["data"]["result"]
    return {series["metric"].get(label, "<none>") for series in result}


def compare(env, org, found, exact):
    """Returns (missing, unexpected) namespaces."""
    expected = EXPECTED.get((env, org), set())
    unexpected = found - expected
    if org == "platform" and expected and not exact:
        unexpected = {ns for ns in unexpected if TENANT.fullmatch(ns)}
    return expected - found, unexpected


def run(window):
    rows = []
    for name, backend, label, query, exact in CHECKS:
        for env in ("dev", "prod"):
            for org in ORGS:
                try:
                    found = namespaces(backend, env, org, label, query, window)
                except OSError as error:
                    rows.append((name, f"{backend}-{env}", org, set(), {f"query failed: {error}"}, set()))
                    continue
                missing, unexpected = compare(env, org, found, exact)
                rows.append((name, f"{backend}-{env}", org, found, missing, unexpected))
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--timeout", type=int, default=180, help="seconds to wait for missing data")
    parser.add_argument("--window", default="5m",
                        help="time range to look at (default 5m; at least 1m, metrics are scraped every 30s)")
    args = parser.parse_args()
    deadline = time.monotonic() + args.timeout
    while True:
        rows = run(args.window)
        if not any(row[4] for row in rows) or time.monotonic() > deadline:
            break
        print("waiting for data ...", flush=True)
        time.sleep(10)

    failed = 0
    for name, endpoint, org, found, missing, unexpected in rows:
        ok = not missing and not unexpected
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name:20} {endpoint:10} {org:9} {', '.join(sorted(found)) or '-'}")
        if missing:
            print(f"       missing:    {', '.join(sorted(missing))}")
        if unexpected:
            print(f"       unexpected: {', '.join(sorted(unexpected))}")
    print(f"\n{len(rows) - failed} of {len(rows)} checks passed")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
