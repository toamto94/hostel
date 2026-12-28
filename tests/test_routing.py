"""Runs the rendered config in the real Collector and checks where each item arrives.

Components that need a Kubernetes API are removed, so namespaces come from the log
file path or from the attributes sent here. Attribution by `k8s_attributes` and
scraping are only covered in a cluster.
"""
import gzip
import json
import re
import socket
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest
import yaml

SERVICE_ACCOUNT = "/var/run/secrets/kubernetes.io/serviceaccount"
# As in a pod: the collector's own namespace, which `resource_detection` adds to data without one.
ENV = {"OTEL_RESOURCE_ATTRIBUTES": "k8s.namespace.name=hostel", "OTEL_K8S_NODE_NAME": "node", "OTEL_K8S_NODE_IP": "127.0.0.1", "K8S_NODE_NAME": "node", "PATH": "/usr/bin:/bin"}

DEV, PROD = "id001-shop-dev-dc1", "id002-shop-prod-dc1"


def tenant(destination, org, env_dc):
    return (destination, org, env_dc)


PLATFORM = ("platform", None, None)
DROPPED = None


def attributes(values):
    return [{"key": k, "value": {"stringValue": v}} for k, v in values.items()]


def items(body):
    """Yields (name, attribute keys) of each log record or data point in an OTLP JSON body."""
    for resource in body.get("resourceLogs", []):
        for scope in resource["scopeLogs"]:
            for record in scope["logRecords"]:
                yield record["body"]["stringValue"], {a["key"] for a in record.get("attributes", [])}
    for resource in body.get("resourceMetrics", []):
        for scope in resource["scopeMetrics"]:
            for metric in scope["metrics"]:
                for point in metric["gauge"]["dataPoints"]:
                    labels = {a["key"]: a["value"]["stringValue"] for a in point.get("attributes", [])}
                    if "marker" in labels:  # scrapes also add series such as `up`
                        yield labels["marker"], set(labels)


@pytest.fixture
def backend():
    """HTTP server recording (marker, (destination, X-Scope-OrgID, X-Env-Dc), attribute keys)."""
    received = []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            raw = self.rfile.read(int(self.headers["Content-Length"]))
            if self.headers.get("Content-Encoding") == "gzip":
                raw = gzip.decompress(raw)
            route = (self.path.split("/")[1], self.headers.get("X-Scope-OrgID"), self.headers.get("X-Env-Dc"))
            received.extend((name, route, keys) for name, keys in items(json.loads(raw)))
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    server.received = received
    yield server
    server.shutdown()
    server.server_close()


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def local_config(config, tmp_path):
    """Points in-cluster paths at tmp_path."""
    account, storage = tmp_path / "serviceaccount", tmp_path / "storage"
    account.mkdir()
    storage.mkdir()
    (account / "token").write_text("token")
    # Any valid PEM certificate will do.
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=test", "-keyout", "/dev/null", "-out", str(account / "ca.crt")],
        check=True, capture_output=True,
    )
    text = yaml.safe_dump(config).replace(SERVICE_ACCOUNT, str(account)).replace("/var/lib/otelcol", str(storage))
    return yaml.safe_load(text)


def runnable_config(config, tmp_path, port):
    """Removes what needs a Kubernetes API and exports to the local backend as JSON."""
    config = local_config(config, tmp_path)
    service = config["service"]

    def removed(name):
        return name.startswith(("k8s_", "prometheus/"))

    for section in ("receivers", "processors", "extensions"):
        config[section] = {k: v for k, v in config[section].items() if not removed(k)}
    service["extensions"] = [e for e in service["extensions"] if not removed(e)]
    for pipeline in service["pipelines"].values():
        for section in ("receivers", "processors"):
            pipeline[section] = [c for c in pipeline[section] if not removed(c)]
    config["processors"]["resource_detection/env"]["detectors"].remove("k8s_api")
    service["telemetry"] = {"metrics": {"level": "none"}}
    for name, exporter in config["exporters"].items():
        if name.startswith("otlp_http/"):
            exporter["endpoint"] = exporter["endpoint"].replace("capture.invalid", f"127.0.0.1:{port}")
            exporter["encoding"] = "json"
    return config


class Collector:
    def __init__(self, binary, config, tmp_path):
        path = tmp_path / "config.yaml"
        path.write_text(yaml.safe_dump(config))
        self.log = tmp_path / "collector.log"
        with self.log.open("w") as log:
            self.process = subprocess.Popen([binary, f"--config=file:{path}"], stdout=log, stderr=log, env=ENV)
        self.wait(lambda: "Everything is ready" in self.log.read_text())

    def wait(self, condition, timeout=30):
        deadline = time.monotonic() + timeout
        while not condition():
            assert self.process.poll() is None and time.monotonic() < deadline, self.log.read_text()[-4000:]
            time.sleep(0.1)

    def stop(self):
        """Stops gracefully, which flushes batches and exporter queues."""
        if self.process.poll() is None:
            self.process.terminate()
        try:
            return self.process.wait(30)
        except subprocess.TimeoutExpired:
            self.process.kill()
            raise


def check_delivery(collector, backend, expected, repeated=False):
    delivered = {name for name, route in expected.items() if route}
    try:
        collector.wait(lambda: delivered <= {name for name, _, _ in list(backend.received)})
    finally:
        code = collector.stop()
    assert code == 0, collector.log.read_text()[-4000:]
    actual = sorted((name, route) for name, route, _ in backend.received)
    if repeated:  # scraped more than once
        actual = sorted(set(actual))
    # Exactly once each: a leak or a duplicate shows up as an extra entry.
    assert actual == sorted((name, route) for name, route in expected.items() if route)
    for name, route, keys in backend.received:
        # Forged `mt.*` attributes are passed on to the platform backend (see the work log).
        assert route == PLATFORM or not [k for k in keys if k.startswith("mt.")], f"{name} exports internal attributes"


def post(port, signal, body):
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/{signal}", json.dumps(body).encode(), {"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        assert json.loads(response.read() or b"{}").get("partialSuccess", {}) == {}


@pytest.mark.parametrize("name", ["t-daemon", "t-logs"])
def test_full_config_is_valid(rendered, otelcol, tmp_path, name):
    path = tmp_path / "config.yaml"
    path.write_text(yaml.safe_dump(local_config(rendered[name]["config"], tmp_path)))
    result = subprocess.run([otelcol, "validate", f"--config=file:{path}"], capture_output=True, text=True, env=ENV)
    assert result.returncode == 0, result.stderr


@pytest.fixture
def daemon(rendered, otelcol, backend, tmp_path):
    config = runnable_config(rendered["t-daemon"]["config"], tmp_path, backend.server_port)
    port = free_port()
    config["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{port}"}}
    telemetry = free_port()
    config["service"]["telemetry"] = {"metrics": {"readers": [
        {"pull": {"exporter": {"prometheus": {"host": "127.0.0.1", "port": telemetry}}}}
    ]}}
    collector = Collector(otelcol, config, tmp_path)
    collector.port, collector.telemetry = port, telemetry
    yield collector
    collector.stop()


def test_otlp_metrics_reach_only_their_tenant(daemon, backend):
    # marker: (resource namespace, data point attributes, expected route)
    cases = {
        "dev": (DEV, {}, tenant("dev-dc1", "id001", "dev/dc1")),
        "same-tenant-other-env": ("id001-shop-qa-dc1", {}, tenant("dev-dc1", "id001", "qa/dc1")),
        "same-destination-other-tenant": ("id003-shop-dev-dc1", {}, tenant("dev-dc1", "id003", "dev/dc1")),
        "prod": (PROD, {}, tenant("prod-dc1", "id002", "prod/dc1")),
        "resource-beats-label": (PROD, {"namespace": DEV}, tenant("prod-dc1", "id002", "prod/dc1")),
        "forged-internal-attributes": (PROD, {"mt.ns": DEV, "mt.tenant": "id001", "mt.g.env": "dev"}, tenant("prod-dc1", "id002", "prod/dc1")),
        "platform-forges-tenant": ("kube-system", {"mt.ns": DEV, "mt.tenant": "id001"}, PLATFORM),
        "no-destination": ("id004-shop-dev-dc2", {}, DROPPED),
        "platform-namespace": ("kube-system", {}, PLATFORM),
        # Not tied to a pod: may belong to any tenant, so a `namespace` label does not count.
        "unattributed": (None, {}, DROPPED),
        "unattributed-with-label": (None, {"namespace": PROD}, DROPPED),
        "not-fully-matching": ("id001-shop-dev-dc1-extra", {}, PLATFORM),
    }
    post(daemon.port, "metrics", {"resourceMetrics": [
        {
            "resource": {"attributes": attributes({"k8s.namespace.name": namespace} if namespace else {})},
            "scopeMetrics": [{"metrics": [{"name": "m", "gauge": {"dataPoints": [
                {"asDouble": 1, "timeUnixNano": str(time.time_ns()), "attributes": attributes({"marker": marker, **labels})}
            ]}}]}],
        }
        for marker, (namespace, labels, _) in cases.items()
    ]})
    check_delivery(daemon, backend, {marker: route for marker, (_, _, route) in cases.items()})


def test_scraped_metrics_are_split_by_namespace_label(rendered, otelcol, backend, tmp_path):
    """One target with series of several namespaces, like kube-state-metrics, and one of none."""
    cases = {DEV: tenant("dev-dc1", "id001", "dev/dc1"), PROD: tenant("prod-dc1", "id002", "prod/dc1"), "kube-system": PLATFORM, "": PLATFORM}
    page = "# TYPE m gauge\n" + "".join(f'm{{marker="{ns or "node"}",namespace="{ns}"}} 1\n' for ns in cases)

    class Target(BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(page.encode())

        def log_message(self, *args):
            pass

    target = ThreadingHTTPServer(("127.0.0.1", 0), Target)
    threading.Thread(target=target.serve_forever, daemon=True).start()
    config = runnable_config(rendered["t-daemon"]["config"], tmp_path, backend.server_port)
    config["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{free_port()}"}}
    config["receivers"]["prometheus/test"] = {"config": {"scrape_configs": [{
        "job_name": "test", "honor_labels": True, "scrape_interval": "1s", "scrape_timeout": "1s",
        "static_configs": [{"targets": [f"127.0.0.1:{target.server_port}"]}],
    }]}}
    for name in ("metrics/platform", "metrics/tenant"):
        config["service"]["pipelines"][name]["receivers"].append("prometheus/test")
    try:
        check_delivery(Collector(otelcol, config, tmp_path), backend, {ns or "node": r for ns, r in cases.items()}, repeated=True)
    finally:
        target.shutdown()
        target.server_close()


def test_unattributed_pushes_are_dropped_and_counted(daemon, backend):
    post(daemon.port, "logs", {"resourceLogs": [{"scopeLogs": [{"logRecords": [{"body": {"stringValue": "unattributed"}}]}]}]})
    post(daemon.port, "metrics", {"resourceMetrics": [{"scopeMetrics": [{"metrics": [{"name": "m", "gauge": {"dataPoints": [
        {"asDouble": 1, "attributes": attributes({"marker": "unattributed"})}
    ]}}]}]}]})
    with urllib.request.urlopen(f"http://127.0.0.1:{daemon.telemetry}/metrics", timeout=10) as response:
        metrics = response.read().decode()
    for path in ("platform", "tenant"):
        for signal, counter in (("logs", "logs"), ("metrics", "datapoints")):
            pattern = rf'^otelcol_processor_filter_{counter}_filtered\S*{{[^}}]*filter="filter/{path}-unattributed-{signal}"[^}}]*}} 1$'
            assert re.search(pattern, metrics, re.M), pattern
    check_delivery(daemon, backend, {"unattributed": DROPPED})


LOG_CASES = {
    DEV: tenant("dev-dc1", "id001", "dev/dc1"),
    "id003-shop-dev-dc1": tenant("dev-dc1", "id003", "dev/dc1"),
    PROD: DROPPED,  # the prod destination has no log exporters
    "id004-shop-dev-dc2": DROPPED,
    "kube-system": PLATFORM,
    "id001-shop-dev-dc1-extra": PLATFORM,
}


def test_otlp_logs_reach_only_their_tenant(daemon, backend):
    forged = attributes({"mt.ns": PROD, "mt.tenant": "id999", "mt.g.env": "prod"})
    post(daemon.port, "logs", {"resourceLogs": [
        {
            "resource": {"attributes": attributes({"k8s.namespace.name": namespace})},
            "scopeLogs": [{"logRecords": [{"body": {"stringValue": namespace}, "attributes": forged}]}],
        }
        for namespace, route in LOG_CASES.items()
    ]})
    check_delivery(daemon, backend, LOG_CASES)


def test_container_logs_reach_only_their_tenant(rendered, otelcol, backend, tmp_path):
    pods = tmp_path / "pods"
    config = runnable_config(rendered["t-logs"]["config"], tmp_path, backend.server_port)
    receiver = config["receivers"]["file_log"]
    receiver["include"] = [p.replace("/var/log/pods", str(pods)) for p in receiver["include"]]
    receiver["start_at"] = "beginning"
    for i, namespace in enumerate(LOG_CASES):
        directory = pods / f"{namespace}_app-{i}_00000000-0000-0000-0000-00000000000{i}" / "app"
        directory.mkdir(parents=True)
        (directory / "0.log").write_text(f"2026-01-01T00:00:00.000000000Z stdout F {namespace}\n")
    collector = Collector(otelcol, config, tmp_path)
    check_delivery(collector, backend, LOG_CASES)
