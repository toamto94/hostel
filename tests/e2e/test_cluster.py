"""End-to-end tests against the running kind cluster (see test/kind/kind.sh).

Opt in with HOSTEL_E2E=1. All kubectl calls name the test cluster's context.
"""
import importlib.util
import json
import os
import subprocess
import time
from pathlib import Path

import pytest
import yaml

KIND = Path(__file__).resolve().parents[2] / "test" / "kind"
TEMPLATE, NEW, ORG = "id001-shop-dev", "id004-new-dev", "id004"

pytestmark = pytest.mark.skipif(not os.environ.get("HOSTEL_E2E"), reason="set HOSTEL_E2E=1 with the kind cluster running")


def kubectl(*args, stdin=None):
    command = ["kubectl", "--context", "kind-hostel", *args]
    return subprocess.run(command, input=stdin, check=True, capture_output=True, text=True).stdout


@pytest.fixture(scope="module")
def verify():
    spec = importlib.util.spec_from_file_location("verify", KIND / "verify.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_every_namespace_reaches_only_its_backend():
    result = subprocess.run([str(KIND / "kind.sh"), "verify", "--timeout", "300"], capture_output=True, text=True)
    assert result.returncode == 0, result.stdout + result.stderr


def collector_pods():
    """UID and restart counts of every collector pod."""
    pods = json.loads(kubectl("-n", "hostel", "get", "pods", "-l", "app.kubernetes.io/component=opentelemetry-collector", "-o", "json"))["items"]
    assert pods
    return {p["metadata"]["uid"]: [c["restartCount"] for c in p["status"]["containerStatuses"]] for p in pods}


@pytest.fixture
def new_tenant():
    """A tenant namespace created after the collectors started."""
    objects = [o for o in yaml.safe_load_all((KIND / "workloads.yaml").read_text())
               if o and TEMPLATE in (o["metadata"]["name"], o["metadata"].get("namespace"))]
    assert {o["kind"] for o in objects} == {"Namespace", "Deployment"}
    config = kubectl("-n", NEW, "create", "configmap", "probe", f"--from-file={KIND / 'probe'}", "--dry-run=client", "-o", "yaml")
    manifest = yaml.safe_dump_all(objects).replace(TEMPLATE, NEW) + "---\n" + config
    try:
        kubectl("apply", "-f", "-", stdin=manifest)
        kubectl("-n", NEW, "rollout", "status", "deployment", "probe", "--timeout=300s")
        yield
    finally:
        kubectl("delete", "namespace", NEW, "--ignore-not-found", "--wait=false")


def test_new_tenant_is_routed_without_restart(verify, request):
    before = collector_pods()
    request.getfixturevalue("new_tenant")
    checks = [c for c in verify.CHECKS if c[4]]  # the checks on probe data
    deadline = time.monotonic() + 300
    while missing := [name for name, backend, label, query, _ in checks
                      if NEW not in verify.namespaces(backend, "dev", ORG, label, query)]:
        assert time.monotonic() < deadline, f"no data from {NEW}: {missing}"
        time.sleep(5)
    for name, backend, label, query, _ in checks:
        for env in ("dev", "prod"):
            for org in {*verify.ORGS, ORG}:
                found = verify.namespaces(backend, env, org, label, query)
                if (env, org) == ("dev", ORG):
                    assert found == {NEW}, f"{name} in {backend}-{env}/{org}"
                else:
                    assert NEW not in found, f"{name} leaked to {backend}-{env}/{org}"
    assert collector_pods() == before, "collectors were restarted or replaced"
