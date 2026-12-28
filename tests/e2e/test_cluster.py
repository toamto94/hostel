"""End-to-end tests against the running kind cluster (see tests/kind).

Opt in with HOSTEL_E2E=1. All kubectl calls name the test cluster's context.

The checks look at the last five minutes, so they also cover the time while a pod
starts and the collector does not know it yet.
"""
import importlib.util
import json
import os
import subprocess
import time
from pathlib import Path

import pytest
import yaml

KIND = Path(__file__).resolve().parents[1] / "kind"
TEMPLATE, NEW, ORG = "id001-shop-dev", "id004-new-dev", "id004"

pytestmark = pytest.mark.skipif(not os.environ.get("HOSTEL_E2E"), reason="set HOSTEL_E2E=1 with the kind cluster running")


def kubectl(*args, stdin=None):
    command = ["kubectl", "--context", "kind-hostel", *args]
    return subprocess.run(command, input=stdin, check=True, capture_output=True, text=True).stdout


def pods(*args):
    items = json.loads(kubectl("get", "pods", *args, "-o", "json"))["items"]
    assert items
    return items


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
    result = subprocess.run([str(KIND / "kind.sh"), "verify", "--timeout", "300"], capture_output=True, text=True)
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


def find_leaks(verify, checks):
    """Lists where data of the new tenant shows up outside its own backend and org."""
    return [
        f"{name} in {backend}-{env}/{org}"
        for name, backend, label, query, _ in checks
        for env in ("dev", "prod")
        for org in (*verify.ORGS, ORG)
        if (env, org) != ("dev", ORG) and NEW in verify.namespaces(backend, env, org, label, query)
    ]


def test_new_tenant_is_routed_without_leak_or_restart(verify, new_tenant):
    checks, before = new_tenant
    assert find_leaks(verify, checks) == []
    for name, backend, label, query, _ in checks:
        assert verify.namespaces(backend, "dev", ORG, label, query) == {NEW}, name
    assert collector_pods() == before, "collectors were restarted or replaced"
