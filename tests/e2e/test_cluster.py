"""End-to-end tests against the running kind cluster (see tests/kind).

Opt in with HOSTEL_E2E=1. All kubectl calls name the test cluster's context.

The routing checks look at the last minute, once every pod has run for longer than
that. What happens while a pod starts is checked on its own, because it is a known
failure (see tests/kind/README.md).
"""
import importlib.util
import json
import os
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path

import pytest
import yaml

KIND = Path(__file__).resolve().parents[1] / "kind"
TEMPLATE, NEW, ORG = "id001-shop-dev", "id004-new-dev", "id004"
SETTLED = 90  # seconds after pod start; more than the 1m window

pytestmark = pytest.mark.skipif(not os.environ.get("HOSTEL_E2E"), reason="set HOSTEL_E2E=1 with the kind cluster running")


def kubectl(*args, stdin=None):
    command = ["kubectl", "--context", "kind-hostel", *args]
    return subprocess.run(command, input=stdin, check=True, capture_output=True, text=True).stdout


def pods(*args):
    items = json.loads(kubectl("get", "pods", *args, "-o", "json"))["items"]
    assert items
    return items


def wait_until_settled():
    """Waits until every probe pod has been running for SETTLED seconds."""
    started = max(
        datetime.fromisoformat(c["state"]["running"]["startedAt"])
        for p in pods("-A", "-l", "app=probe") for c in p["status"]["containerStatuses"]
    )
    time.sleep(max(0, SETTLED - (datetime.now(timezone.utc) - started).total_seconds()))


def collector_pods():
    """UID and restart counts of every collector pod."""
    return {
        p["metadata"]["uid"]: [c["restartCount"] for c in p["status"]["containerStatuses"]]
        for p in pods("-n", "hostel", "-l", "app.kubernetes.io/component=opentelemetry-collector")
    }


@pytest.fixture(scope="module")
def verify():
    spec = importlib.util.spec_from_file_location("verify", KIND / "verify.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_every_namespace_reaches_only_its_backend():
    wait_until_settled()
    result = subprocess.run([str(KIND / "kind.sh"), "verify", "--window", "1m"], capture_output=True, text=True)
    assert result.returncode == 0, result.stdout + result.stderr


@pytest.fixture(scope="module")
def new_tenant(verify):
    """Creates a tenant namespace while the collectors run and waits for its data."""
    before = collector_pods()
    objects = [o for o in yaml.safe_load_all((KIND / "workloads.yaml").read_text())
               if o and TEMPLATE in (o["metadata"]["name"], o["metadata"].get("namespace"))]
    assert {o["kind"] for o in objects} == {"Namespace", "Deployment"}
    config = kubectl("-n", NEW, "create", "configmap", "probe", f"--from-file={KIND / 'probe'}", "--dry-run=client", "-o", "yaml")
    manifest = yaml.safe_dump_all(objects).replace(TEMPLATE, NEW) + "---\n" + config
    probe_checks = [c for c in verify.CHECKS if c[4]]
    try:
        kubectl("apply", "-f", "-", stdin=manifest)
        kubectl("-n", NEW, "rollout", "status", "deployment", "probe", "--timeout=300s")
        deadline = time.monotonic() + 300
        while missing := [name for name, backend, label, query, _ in probe_checks
                          if NEW not in verify.namespaces(backend, "dev", ORG, label, query)]:
            assert time.monotonic() < deadline, f"no data from {NEW}: {missing}"
            time.sleep(5)
        yield probe_checks, before
    finally:
        kubectl("delete", "namespace", NEW, "--ignore-not-found", "--wait=false")


def find_leaks(verify, checks, window):
    """Lists where data of the new tenant shows up outside its own backend and org."""
    return [
        f"{name} in {backend}-{env}/{org}"
        for name, backend, label, query, _ in checks
        for env in ("dev", "prod")
        for org in (*verify.ORGS, ORG)
        if (env, org) != ("dev", ORG) and NEW in verify.namespaces(backend, env, org, label, query, window)
    ]


@pytest.mark.xfail(raises=AssertionError, reason="chart bug: the first OTLP push of a new pod goes to the platform org")
def test_new_pod_does_not_leak_while_starting(verify, new_tenant):
    assert find_leaks(verify, new_tenant[0], "5m") == []


def test_new_tenant_is_routed_without_restart(verify, new_tenant):
    checks, before = new_tenant
    wait_until_settled()
    assert find_leaks(verify, checks, "1m") == []
    for name, backend, label, query, _ in checks:
        assert verify.namespaces(backend, "dev", ORG, label, query, "1m") == {NEW}, name
    assert collector_pods() == before, "collectors were restarted or replaced"
