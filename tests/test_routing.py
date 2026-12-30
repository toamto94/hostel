"""Runs the rendered config in the real Collector and checks where each item arrives.

Pushed data is attributed by the real `k8s_attributes` processor: a fake Kubernetes
API lists one pod per loopback address, and `post` connects from that address. The
other components that need a Kubernetes API are removed.
"""
import base64
import gzip
import http.client
import json
import re
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

import pytest
import yaml

from conftest import ROOT, VALUES, collectors, helm_template, readme_examples

SERVICE_ACCOUNT = "/var/run/secrets/kubernetes.io/serviceaccount"
# As in a pod: the collector's own identity, which `resource_detection` reads.
OWN = {
    "k8s.pod.name": "collector", "k8s.namespace.name": "hostel", "k8s.pod.ip": "127.0.9.9",
    "k8s.node.name": "node", "host.name": "node", "k8s.node.ip": "127.0.0.1", "k8s.cluster.name": "test",
}
ENV = {"OTEL_RESOURCE_ATTRIBUTES": ",".join(f"{k}={v}" for k, v in OWN.items()), "OTEL_K8S_NODE_NAME": "node", "OTEL_K8S_NODE_IP": "127.0.0.1", "K8S_NODE_NAME": "node", "PATH": "/usr/bin:/bin"}

DEV, PROD = "id001-shop-dev-dc1", "id002-shop-prod-dc1"


def tenant(destination, org, env_dc):
    return (destination, org, env_dc)


PLATFORM = ("platform", None, None)
DROPPED = None
# Loopback address without a pod.
UNKNOWN = "127.0.2.1"


def attributes(values):
    return [{"key": k, "value": {"stringValue": v}} for k, v in values.items()]


def items(body):
    """Yields (name, attribute keys) of each log record or data point in an OTLP JSON body."""
    for resource in body.get("resourceLogs", []):
        for scope in resource["scopeLogs"]:
            for record in scope["logRecords"]:
                values = {a["key"]: a["value"].get("stringValue") for a in record.get("attributes", [])}
                yield values.get("event.name") or record["body"]["stringValue"], set(values)
    for resource in body.get("resourceMetrics", []):
        for scope in resource["scopeMetrics"]:
            for metric in scope["metrics"]:
                for point in metric["gauge"]["dataPoints"]:
                    labels = {a["key"]: a["value"]["stringValue"] for a in point.get("attributes", [])}
                    if "marker" in labels:  # scrapes also add series such as `up`
                        yield labels["marker"], set(labels)


@pytest.fixture
def backend():
    """HTTP server recording (marker, (destination, X-Scope-OrgID, X-Env-Dc), attribute keys).

    `resources` maps each marker to its resource attributes. Requests of the tenants in
    `over_limit` are answered with 429 and only recorded in `refused`.
    """
    received, resources = [], {}

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            raw = self.rfile.read(int(self.headers["Content-Length"]))
            if self.headers.get("Content-Encoding") == "gzip":
                raw = gzip.decompress(raw)
            route = (self.path.split("/")[1], self.headers.get("X-Scope-OrgID"), self.headers.get("X-Env-Dc"))
            if route[1] in server.over_limit:
                server.refused.append(route[1])
                self.send_response(429)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            body = json.loads(raw)
            for signal in ("resourceLogs", "resourceMetrics"):
                for resource in body.get(signal, []):
                    found = {a["key"]: a["value"].get("stringValue") for a in resource["resource"].get("attributes", [])}
                    resources.update({name: found for name, _ in items({signal: [resource]})})
            received.extend((name, route, keys) for name, keys in items(body))
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    server.received, server.resources = received, resources
    server.over_limit, server.refused = set(), []
    yield server
    server.shutdown()
    server.server_close()


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def pod(namespace, ip, annotations=None, name="app"):
    return {
        "metadata": {
            "name": name, "namespace": namespace, "uid": f"uid-{ip}", "resourceVersion": "1",
            "annotations": annotations or {}, "labels": {"app.kubernetes.io/component": f"component-of-{namespace}"},
        },
        "spec": {"nodeName": "node", "containers": [{"name": "app", "image": "app:1"}]},
        "status": {"phase": "Running", "podIP": ip, "podIPs": [{"ip": ip}], "startTime": "2026-01-01T00:00:00Z"},
    }


def namespace(name, labels):
    return {"metadata": {"name": name, "uid": f"uid-{name}", "resourceVersion": "1", "labels": {"kubernetes.io/metadata.name": name, **labels}}}


@pytest.fixture
def kubernetes(tmp_path):
    """Fake Kubernetes API that serves `server.pods`, `server.namespaces` (name to labels)
    and empty lists of everything else."""
    stopped = threading.Event()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            url = urlsplit(self.path)
            query = parse_qs(url.query)
            if "sendInitialEvents" in query:  # clients fall back to a plain list
                return self.reply(422, {"kind": "Status", "apiVersion": "v1", "status": "Failure", "reason": "Invalid", "code": 422})
            if "watch" in query:  # nothing changes
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.flush()
                stopped.wait()
                return
            resource = url.path.rsplit("/", 1)[-1]
            version = "v1" if url.path.startswith("/api/") else "/".join(url.path.split("/")[2:4])
            kind = {"pods": "Pod", "namespaces": "Namespace", "nodes": "Node", "replicasets": "ReplicaSet"}.get(resource, "Unknown")
            items = {"pods": server.pods, "namespaces": [namespace(*n) for n in server.namespaces.items()]}.get(resource, [])
            if "metadata.name=none" in query.get("fieldSelector", []):
                items = []
            self.reply(200, {"kind": f"{kind}List", "apiVersion": version, "metadata": {"resourceVersion": "1"}, "items": items})

        def reply(self, code, body):
            raw = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.pods, server.namespaces = [], {}
    server.kubeconfig = tmp_path / "kubeconfig"
    server.kubeconfig.write_text(yaml.safe_dump({
        "apiVersion": "v1", "kind": "Config", "current-context": "fake",
        "clusters": [{"name": "fake", "cluster": {"server": f"http://127.0.0.1:{server.server_port}"}}],
        "users": [{"name": "fake", "user": {}}],
        "contexts": [{"name": "fake", "context": {"cluster": "fake", "user": "fake"}}],
    }))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server
    stopped.set()
    server.shutdown()
    server.server_close()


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


def runnable_config(config, tmp_path, port, keep=()):
    """Removes what needs a Kubernetes API and exports to the local backend as JSON.

    Components whose name starts with an entry of `keep` stay.
    """
    config = local_config(config, tmp_path)
    service = config["service"]

    def removed(name):
        return name.startswith(("k8s_", "prometheus/")) and not name.startswith(tuple(keep))

    for section in ("receivers", "processors", "extensions"):
        config[section] = {k: v for k, v in config[section].items() if not removed(k)}
    service["extensions"] = [e for e in service["extensions"] if not removed(e)]
    for pipeline in service["pipelines"].values():
        for section in ("receivers", "processors"):
            pipeline[section] = [c for c in pipeline[section] if not removed(c)]
    for name, processor in config["processors"].items():
        if name.startswith("k8s_attributes"):
            processor["auth_type"] = "kubeConfig"
    config["processors"]["resource_detection/env"]["detectors"].remove("k8s_api")
    service["telemetry"] = {"metrics": {"level": "none"}}
    for name, exporter in config["exporters"].items():
        if name.startswith("otlp_http/"):
            exporter["endpoint"] = exporter["endpoint"].replace("capture.invalid", f"127.0.0.1:{port}")
            exporter["encoding"] = "json"
    return config


class Collector:
    def __init__(self, binary, config, tmp_path, env=None):
        path = tmp_path / "config.yaml"
        path.write_text(yaml.safe_dump(config))
        self.log = tmp_path / "collector.log"
        with self.log.open("w") as log:
            self.process = subprocess.Popen([binary, f"--config=file:{path}"], stdout=log, stderr=log, env={**ENV, **(env or {})})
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
        # Forged `hostel.*` attributes are passed on to the platform backend (see docs/design.md).
        assert route == PLATFORM or not [k for k in keys if k.startswith("hostel.")], f"{name} exports internal attributes"


def post(port, signal, body, source="127.0.0.1", headers=None):
    """Pushes OTLP/JSON from the loopback address `source`, i.e. as the pod with that IP."""
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10, source_address=(source, 0))
    try:
        connection.request("POST", f"/v1/{signal}", json.dumps(body), {"Content-Type": "application/json", **(headers or {})})
        response = connection.getresponse()
        text = response.read()
        assert response.status == 200, text
        assert json.loads(text or b"{}").get("partialSuccess", {}) == {}
    finally:
        connection.close()


@pytest.mark.parametrize("name", ["t-daemon", "t-logs"])
def test_full_config_is_valid(rendered, otelcol, tmp_path, name):
    path = tmp_path / "config.yaml"
    path.write_text(yaml.safe_dump(local_config(rendered[name]["config"], tmp_path)))
    result = subprocess.run([otelcol, "validate", f"--config=file:{path}"], capture_output=True, text=True, env=ENV)
    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize("name", ["t-daemon", "t-logs"])
def test_readme_processors_example_is_valid(otelcol, tmp_path, name):
    quick_start, example = readme_examples()
    example["tenantNamespaceSelector"] = quick_start["tenantNamespaceSelector"]
    specs = collectors(helm_template(values=example, tmp_path=tmp_path))
    signal, step = ("logs", "transform/tenant-schema") if name == "t-logs" else ("metrics", "filter/allowlist")
    pipelines = specs[name]["config"]["service"]["pipelines"]
    assert [p for p, v in pipelines.items() if p.startswith(f"{signal}/tenant-dev") and step in v["processors"]]
    test_full_config_is_valid(specs, otelcol, tmp_path, name)


def test_sender_is_told_to_retry_when_memory_is_short(rendered, otelcol, backend, tmp_path):
    config = runnable_config(rendered["t-daemon"]["config"], tmp_path, backend.server_port)
    port = free_port()
    config["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{port}"}}
    config["processors"]["memory_limiter"] = {"check_interval": "100ms", "limit_mib": 2, "spike_limit_mib": 1}
    collector = Collector(otelcol, config, tmp_path)
    try:
        collector.wait(lambda: "Refusing data" in collector.log.read_text())
        body = json.dumps({"resourceLogs": [{"scopeLogs": [{"logRecords": [{"body": {"stringValue": "x"}}]}]}]})
        request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/logs", body.encode(), {"Content-Type": "application/json"})
        with pytest.raises(urllib.error.HTTPError) as error:
            urllib.request.urlopen(request, timeout=10)
        assert error.value.code == 503
    finally:
        collector.stop()


@pytest.fixture
def start_daemon(rendered, otelcol, backend, kubernetes, tmp_path):
    """Starts the daemon Collector in a cluster with the given pods."""
    if sys.platform != "linux":
        pytest.skip("only Linux can connect from any loopback address")
    started = []

    def start(pods, specs=rendered):
        kubernetes.pods = pods
        config = runnable_config(specs["t-daemon"]["config"], tmp_path, backend.server_port, keep=["k8s_attributes"])
        port, telemetry = free_port(), free_port()
        config["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{port}"}}
        trusted_port = free_port()
        if "otlp/trusted" in config["receivers"]:
            config["receivers"]["otlp/trusted"]["protocols"]["http"]["endpoint"] = f"127.0.0.1:{trusted_port}"
            users = tmp_path / "htpasswd"
            users.write_text("edge:secret\nother:secret\n")
            config["extensions"]["basic_auth/push"]["htpasswd"]["file"] = str(users)
        config["service"]["telemetry"] = {"metrics": {"readers": [
            {"pull": {"exporter": {"prometheus": {"host": "127.0.0.1", "port": telemetry}}}}
        ]}}
        # Wait for the pods, so that no push arrives before its pod is known.
        for processor in config["processors"]:
            if processor.startswith("k8s_attributes"):
                config["processors"][processor]["wait_for_metadata"] = True
        collector = Collector(otelcol, config, tmp_path, {"KUBECONFIG": str(kubernetes.kubeconfig)})
        started.append(collector)
        collector.port, collector.trusted_port, collector.telemetry = port, trusted_port, telemetry
        return collector

    yield start
    for collector in started:
        collector.stop()


def push(daemon, signal, marker, source, resource=None, labels=None, user=None):
    """Pushes one item. `resource` is a dict, or a list of pairs to send a key twice.

    With `user`, it goes to the receiver that checks the password.
    """
    pairs = resource.items() if isinstance(resource, dict) else resource or []
    sender = {"attributes": [{"key": k, "value": {"stringValue": v}} for k, v in pairs]}
    if signal == "logs":
        record = {"body": {"stringValue": marker}, "attributes": attributes(labels or {})}
        body = {"resourceLogs": [{"resource": sender, "scopeLogs": [{"logRecords": [record]}]}]}
    else:
        point = {"asDouble": 1, "timeUnixNano": str(time.time_ns()), "attributes": attributes({"marker": marker, **(labels or {})})}
        body = {"resourceMetrics": [{"resource": sender, "scopeMetrics": [{"metrics": [{"name": "m", "gauge": {"dataPoints": [point]}}]}]}]}
    if user:
        token = base64.b64encode(f"{user}:secret".encode()).decode()
        post(daemon.trusted_port, signal, body, source, {"Authorization": f"Basic {token}"})
    else:
        post(daemon.port, signal, body, source)


def pods_by_namespace(namespaces):
    return {ns: f"127.0.1.{i}" for i, ns in enumerate(namespaces, 1)}


def test_otlp_metrics_reach_only_their_tenant(start_daemon, backend):
    # marker: (namespace of the pod, data point attributes, expected route)
    cases = {
        "dev": (DEV, {}, tenant("dev-dc1", "id001", "dev/dc1")),
        "same-tenant-other-env": ("id001-shop-qa-dc1", {}, tenant("dev-dc1", "id001", "qa/dc1")),
        "same-destination-other-tenant": ("id003-shop-dev-dc1", {}, tenant("dev-dc1", "id003", "dev/dc1")),
        "prod": (PROD, {}, tenant("prod-dc1", "id002", "prod/dc1")),
        "resource-beats-label": (PROD, {"namespace": DEV}, tenant("prod-dc1", "id002", "prod/dc1")),
        "forged-internal-attributes": (PROD, {"hostel.namespace": DEV, "hostel.tenant": "id001", "hostel.env": "dev"}, tenant("prod-dc1", "id002", "prod/dc1")),
        "platform-forges-tenant": ("kube-system", {"hostel.namespace": DEV, "hostel.tenant": "id001"}, PLATFORM),
        # The label is only trusted on scraped metrics.
        "platform-forges-label": ("kube-system", {"namespace": DEV}, DROPPED),
        "no-destination": ("id004-shop-dev-dc2", {}, DROPPED),
        "platform-namespace": ("kube-system", {}, PLATFORM),
        # Not tied to a pod: may belong to any tenant, so a `namespace` label does not count.
        "unattributed": (None, {}, DROPPED),
        "unattributed-with-label": (None, {"namespace": PROD}, DROPPED),
        "not-fully-matching": ("id001-shop-dev-dc1-extra", {}, PLATFORM),
    }
    ips = pods_by_namespace({namespace for namespace, _, _ in cases.values() if namespace})
    daemon = start_daemon([pod(namespace, ip) for namespace, ip in ips.items()])
    for marker, (namespace, labels, _) in cases.items():
        push(daemon, "metrics", marker, ips.get(namespace, UNKNOWN), labels=labels)
    check_delivery(daemon, backend, {marker: route for marker, (_, _, route) in cases.items()})


def test_rejected_tenant_does_not_hold_up_others(start_daemon, backend):
    """With one queue, the retries of the first tenant would block the second one."""
    ips = pods_by_namespace([DEV, "id003-shop-dev-dc1"])
    daemon = start_daemon([pod(namespace, ip) for namespace, ip in ips.items()])
    backend.over_limit.add("id001")
    push(daemon, "metrics", "noisy", ips[DEV])
    daemon.wait(lambda: backend.refused)
    push(daemon, "metrics", "quiet", ips["id003-shop-dev-dc1"])
    # The first retry comes after at least 2.5 s.
    daemon.wait(lambda: backend.received, timeout=2.4)
    assert [name for name, _, _ in backend.received] == ["quiet"]


@pytest.fixture(scope="session")
def trusting_values():
    """The example of docs/routing.md, which trusts the user `edge`."""
    [example] = re.findall(r"```yaml\n(platformDestination:.*?)```", (ROOT / "docs/routing.md").read_text(), re.S)
    return yaml.safe_load(example)


@pytest.fixture(scope="session")
def trusting(trusting_values, tmp_path_factory):
    return collectors(helm_template(VALUES, values=trusting_values, tmp_path=tmp_path_factory.mktemp("trusting")))


@pytest.mark.parametrize("trusted", [False, True])
@pytest.mark.parametrize("signal", ["metrics", "logs"])
def test_pushed_claims_do_not_change_the_tenant(start_daemon, backend, rendered, trusting, signal, trusted):
    """A pod cannot pose as a pod of another namespace, whatever it sends."""
    attacker, victim, platform, annotated = "127.0.1.1", "127.0.1.2", "127.0.1.3", "127.0.1.4"
    own = tenant("dev-dc1", "id003", "dev/dc1")
    victim_pod = {"k8s.pod.name": "victim", "k8s.namespace.name": DEV}
    # marker: (source address, resource attributes, expected route)
    cases = {
        "namespace": (attacker, {"k8s.namespace.name": DEV}, own),
        "pod-uid": (attacker, {"k8s.pod.uid": f"uid-{victim}"}, own),
        "pod-ip": (attacker, {"k8s.pod.ip": victim}, own),
        "pod-name": (attacker, victim_pod, own),
        "pod-name-and-node": (attacker, {**victim_pod, "k8s.node.name": "node"}, own),
        "key-sent-twice": (attacker, [("k8s.namespace.name", DEV), ("k8s.namespace.name", DEV)], own),
        "claims-platform": (attacker, {"k8s.namespace.name": "kube-system"}, own),
        "internal-attributes": (attacker, {"hostel.namespace": DEV, "mt.claimed": "kube-system"}, own),
        "own-identity": (victim, {**victim_pod, "k8s.pod.uid": f"uid-{victim}"}, tenant("dev-dc1", "id001", "dev/dc1")),
        "platform-claims-tenant": (platform, {"k8s.namespace.name": DEV}, PLATFORM),
        # `resource.opentelemetry.io/` annotations become resource attributes.
        "pod-annotation": (annotated, {}, own),
        # No known pod: host network, outside the cluster, or a pod that just started.
        "unknown-claims-tenant": (UNKNOWN, {"k8s.namespace.name": DEV}, DROPPED),
        "unknown-claims-pod": (UNKNOWN, {"k8s.pod.uid": f"uid-{victim}"}, DROPPED),
        "unknown-claims-platform": (UNKNOWN, {"k8s.namespace.name": "kube-system"}, PLATFORM if trusted else DROPPED),
        "unknown-claims-internal": (UNKNOWN, {"mt.claimed": "kube-system"}, DROPPED),
    }
    daemon = start_daemon([
        pod("id003-shop-dev-dc1", attacker),
        pod(DEV, victim, name="victim"),
        pod("kube-system", platform),
        pod("id003-shop-dev-dc1", annotated, {"resource.opentelemetry.io/k8s.namespace.name": DEV}),
    ], trusting if trusted else rendered)
    user = "edge" if trusted else None
    for marker, (source, resource, _) in cases.items():
        push(daemon, signal, marker, source, resource, user=user)
    if trusted:
        for marker, other in (("no-user", None), ("other-user", "other")):
            cases[marker] = (UNKNOWN, {}, DROPPED)
            push(daemon, signal, marker, UNKNOWN, {"k8s.namespace.name": "kube-system"}, user=other)
    if signal == "metrics":  # an unverified platform claim does not make the label trusted
        cases["unknown-claims-platform-and-label"] = (UNKNOWN, {}, DROPPED)
        push(daemon, signal, "unknown-claims-platform-and-label", UNKNOWN, {"k8s.namespace.name": "kube-system"}, {"namespace": DEV}, user=user)
    check_delivery(daemon, backend, {marker: route for marker, (_, _, route) in cases.items()})


def test_scraped_pod_cannot_claim_another_namespace(rendered, otelcol, backend, kubernetes, tmp_path):
    """Labels of `target_info` become resource attributes, which must not hold another identity."""
    page = (
        "# TYPE target_info gauge\n"
        f'target_info{{"k8s.namespace.name"="{DEV}","k8s.pod.uid"="uid-of-victim"}} 1\n'
        "# TYPE m gauge\n"
        f'm{{marker="scraped",namespace="{DEV}"}} 1\n'
    )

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
    kubernetes.pods = [pod(PROD, "127.0.0.1", {"prometheus.io/scrape": "true", "prometheus.io/port": str(target.server_port)})]
    config = runnable_config(rendered["t-daemon"]["config"], tmp_path, backend.server_port, keep=["k8s_attributes", "prometheus/pod_annotations"])
    config["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{free_port()}"}}
    [job] = config["receivers"]["prometheus/pod_annotations"]["config"]["scrape_configs"]
    job.update(scrape_interval="1s", scrape_timeout="1s")
    job["kubernetes_sd_configs"][0]["kubeconfig_file"] = str(kubernetes.kubeconfig)
    collector = Collector(otelcol, config, tmp_path, {"KUBECONFIG": str(kubernetes.kubeconfig)})
    try:
        check_delivery(collector, backend, {"scraped": tenant("prod-dc1", "id002", "prod/dc1")}, repeated=True)
    finally:
        target.shutdown()
        target.server_close()


@pytest.fixture
def pages():
    """HTTP server for scrapes: `server.pages` maps a path to the text of its metrics page."""
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(server.pages[self.path].encode())

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.pages = {}
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server
    server.shutdown()
    server.server_close()


def scrape_job(pages, name, namespace, claims, **settings):
    """Job for one target. The service discovery found it in `namespace`, or found no namespace.

    Its page claims a namespace in the places in `claims`: `target_info` or `label`.
    """
    label = f',namespace="{DEV}"' if "label" in claims else ""
    pages.pages[f"/{name}"] = f'# TYPE m gauge\nm{{marker="{name}"{label}}} 1\n'
    if "target_info" in claims:
        pages.pages[f"/{name}"] += f'# TYPE target_info gauge\ntarget_info{{"k8s.namespace.name"="{DEV}"}} 1\n'
    return {
        "job_name": name, "metrics_path": f"/{name}", "scrape_interval": "1s", "scrape_timeout": "1s", "honor_labels": True,
        "static_configs": [{"targets": [f"127.0.0.1:{pages.server_port}"], "labels": {"__meta_kubernetes_namespace": namespace} if namespace else {}}],
        **settings,
    }


def test_own_scrape_jobs_cannot_choose_a_tenant(otelcol, backend, pages, tmp_path):
    """Only the namespace of the scraped pod counts, unless the receiver is trusted."""
    own = tenant("prod-dc1", "id002", "prod/dc1")
    # name: (namespace of the pod, where its page claims to be in DEV, expected route)
    cases = {
        "tenant": (PROD, [], own),
        "tenant-target-info": (PROD, ["target_info"], own),
        "tenant-label": (PROD, ["label"], own),
        "platform": ("kube-system", [], PLATFORM),
        "platform-target-info": ("kube-system", ["target_info"], PLATFORM),
        "platform-label": ("kube-system", ["label"], DROPPED),
        "unknown": (None, [], PLATFORM),
        "unknown-label": (None, ["label"], DROPPED),
    }
    receivers = {
        "prometheus/own": [scrape_job(pages, name, namespace, claims) for name, (namespace, claims, _) in cases.items()],
        "prometheus/trusted": [
            scrape_job(pages, "trusted-label", "kube-system", ["label"]),
            scrape_job(pages, "trusted-target-info", "kube-system", ["target_info"]),
        ],
    }
    expected = {name: route for name, (_, _, route) in cases.items()}
    expected |= {"trusted-label": tenant("dev-dc1", "id001", "dev/dc1"), "trusted-target-info": PLATFORM}
    values = {"collectors": {"daemon": {
        "presets": {"tenantMetrics": {"trustedReceivers": ["prometheus/trusted"]}},
        "config": {
            "receivers": {name: {"config": {"scrape_configs": jobs}} for name, jobs in receivers.items()},
            "service": {"pipelines": {"metrics": {"receivers": ["otlp", *receivers]}}},
        },
    }}}
    specs = collectors(helm_template(VALUES, values=values, tmp_path=tmp_path))
    config = runnable_config(specs["t-daemon"]["config"], tmp_path, backend.server_port, keep=list(receivers))
    config["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{free_port()}"}}
    telemetry = free_port()
    config["service"]["telemetry"] = {"metrics": {"readers": [
        {"pull": {"exporter": {"prometheus": {"host": "127.0.0.1", "port": telemetry}}}}
    ]}}
    collector = Collector(otelcol, config, tmp_path)

    def dropped():
        with urllib.request.urlopen(f"http://127.0.0.1:{telemetry}/metrics", timeout=10) as response:
            pattern = r'^otelcol_processor_filter_datapoints_filtered\S*{[^}]*filter="filter/claimed-namespace-metrics"[^}]*} ([0-9.]+)$'
            found = re.search(pattern, response.read().decode(), re.M)
        return found and float(found[1]) >= 4  # both series, at least twice

    try:
        collector.wait(dropped)
        check_delivery(collector, backend, expected, repeated=True)
    finally:
        collector.stop()


def scrape_by_namespace_label(specs, otelcol, backend, tmp_path, cases):
    """Scrapes one target with a series per namespace in `cases`, like kube-state-metrics."""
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
    config = runnable_config(specs["t-daemon"]["config"], tmp_path, backend.server_port)
    config["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{free_port()}"}}
    config["receivers"]["prometheus/test"] = {"config": {"scrape_configs": [{
        "job_name": "test", "honor_labels": True, "scrape_interval": "1s", "scrape_timeout": "1s",
        "static_configs": [{"targets": [f"127.0.0.1:{target.server_port}"]}],
    }]}}
    config["service"]["pipelines"]["metrics/entry"]["receivers"].append("prometheus/test")
    try:
        collector = Collector(otelcol, config, tmp_path)
        check_delivery(collector, backend, {ns or "node": r for ns, r in cases.items()}, repeated=True)
        return collector
    finally:
        target.shutdown()
        target.server_close()


def test_scraped_metrics_are_split_by_namespace_label(rendered, otelcol, backend, tmp_path):
    cases = {DEV: tenant("dev-dc1", "id001", "dev/dc1"), PROD: tenant("prod-dc1", "id002", "prod/dc1"), "kube-system": PLATFORM, "": PLATFORM}
    scrape_by_namespace_label(rendered, otelcol, backend, tmp_path, cases)


def test_unattributed_pushes_are_dropped_and_counted(start_daemon, backend):
    daemon = start_daemon([])
    for signal in ("logs", "metrics"):
        push(daemon, signal, "unattributed", UNKNOWN, {"k8s.namespace.name": "kube-system"})
    with urllib.request.urlopen(f"http://127.0.0.1:{daemon.telemetry}/metrics", timeout=10) as response:
        metrics = response.read().decode()
    for signal, counter in (("logs", "logs"), ("metrics", "datapoints")):
        pattern = rf'^otelcol_processor_filter_{counter}_filtered\S*{{[^}}]*filter="filter/tenant-unattributed-{signal}"[^}}]*}} 1$'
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


def test_otlp_logs_reach_only_their_tenant(start_daemon, backend):
    forged = {"hostel.namespace": PROD, "hostel.tenant": "id999", "hostel.env": "prod"}
    ips = pods_by_namespace(LOG_CASES)
    daemon = start_daemon([pod(namespace, ip) for namespace, ip in ips.items()])
    for namespace, ip in ips.items():
        push(daemon, "logs", namespace, ip, labels=forged)
    check_delivery(daemon, backend, LOG_CASES)


@pytest.mark.parametrize("signal", ["metrics", "logs"])
def test_header_and_metadata_values_can_change_case(start_daemon, backend, tmp_path, signal):
    values = {"tenantHeaders": {"X-Scope-OrgID": "{tenant|upper}"}, "tenantMetadata": {"topic": "{env|upper}/{dc|lower}"}}
    specs = collectors(helm_template(VALUES, values=values, tmp_path=tmp_path))
    # The backend sees headers only, so send the metadata as one.
    for header in specs["t-daemon"]["config"]["extensions"]["headers_setter/tenant"]["headers"]:
        if header["key"] == "X-Env-Dc":
            header["from_context"] = "topic"
    # `match` and the platform path still work on the lowercase names.
    cases = {
        DEV: tenant("dev-dc1", "ID001", "DEV/dc1"),
        "id003-shop-dev-dc1": tenant("dev-dc1", "ID003", "DEV/dc1"),
        "kube-system": PLATFORM,
    }
    if signal == "metrics":  # the test values have no prod destination for logs
        cases[PROD] = tenant("prod-dc1", "ID002", "PROD/dc1")
    ips = pods_by_namespace(cases)
    daemon = start_daemon([pod(namespace, ip) for namespace, ip in ips.items()], specs)
    for namespace, ip in ips.items():
        push(daemon, signal, namespace, ip)
    check_delivery(daemon, backend, cases)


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


def test_waiting_logs_survive_a_crash(rendered, otelcol, backend, tmp_path):
    """The backends are down until the collector was killed and started again."""
    pods = tmp_path / "pods"
    config = runnable_config(rendered["t-logs"]["config"], tmp_path, backend.server_port)
    receiver = config["receivers"]["file_log"]
    receiver["include"] = [p.replace("/var/log/pods", str(pods)) for p in receiver["include"]]
    receiver["start_at"] = "beginning"
    down = free_port()
    outage = yaml.safe_load(yaml.safe_dump(config).replace(f":{backend.server_port}/", f":{down}/"))
    for i, namespace in enumerate(LOG_CASES):
        directory = pods / f"{namespace}_app-{i}_00000000-0000-0000-0000-00000000000{i}" / "app"
        directory.mkdir(parents=True)
        (directory / "0.log").write_text(f"2026-01-01T00:00:00.000000000Z stdout F {namespace}\n")
    first = Collector(otelcol, outage, tmp_path)
    # The MD5 of the two tenants starts with `d` and `b`.
    exporters = {f"otlp_http/{name}" for name in ("platform-logs-central", r"tenant-dev-dc1-logs-loki\.3", r"tenant-dev-dc1-logs-loki\.2")}
    # The queue is written before the first attempt to send.
    first.wait(lambda: all(re.search(rf"Will retry.*{name}", first.log.read_text()) for name in exporters))
    first.process.kill()
    first.process.wait()
    assert not backend.received
    # New lines only, so everything that arrives was in the queue.
    receiver["start_at"] = "end"
    check_delivery(Collector(otelcol, config, tmp_path), backend, LOG_CASES)


def identity(backend, marker):
    """The attributes of an item that say which pod and node it belongs to."""
    keys = {"k8s.namespace.name", "k8s.pod.name", "k8s.pod.ip", "k8s.node.name", "k8s.node.ip", "host.name", "host.id", "k8s.cluster.name"}
    return {k: v for k, v in backend.resources[marker].items() if k in keys}


NODE = {k: OWN[k] for k in ("k8s.node.name", "k8s.node.ip", "host.name", "k8s.cluster.name")}


@pytest.mark.parametrize("signal", ["metrics", "logs"])
def test_pushed_data_never_gets_the_collectors_pod(start_daemon, backend, trusting, signal):
    daemon = start_daemon([pod(DEV, "127.0.1.1")], trusting)
    push(daemon, signal, "known", "127.0.1.1")
    push(daemon, signal, "unknown", UNKNOWN, {"k8s.namespace.name": "kube-system"}, user="edge")
    check_delivery(daemon, backend, {"known": tenant("dev-dc1", "id001", "dev/dc1"), "unknown": PLATFORM})
    assert identity(backend, "known") == {**NODE, "k8s.namespace.name": DEV, "k8s.pod.name": "app", "k8s.pod.ip": "127.0.1.1"}
    # Without a known pod, `k8s_attributes` takes the address of the sender.
    assert identity(backend, "unknown") == {"k8s.cluster.name": "test", "k8s.namespace.name": "kube-system", "k8s.pod.ip": UNKNOWN}


@pytest.mark.parametrize("signal", ["metrics", "logs"])
def test_pushed_data_without_a_pod_names_only_the_node_it_sent(start_daemon, backend, trusting, signal):
    """Trusted host-network pods and senders outside the cluster do not get the node of the collector."""
    platform = {"k8s.namespace.name": "kube-system"}
    # marker: (attributes the sender sets, expected node attributes)
    cases = {
        "none": ({}, {}),
        "node": ({"k8s.node.name": "other"}, {"k8s.node.name": "other", "host.name": "other"}),
        "host": ({"host.name": "vm", "host.id": "1"}, {"host.name": "vm", "host.id": "1"}),
        "node-and-host": ({"k8s.node.name": "other", "host.name": "vm"}, {"k8s.node.name": "other", "host.name": "vm"}),
        "internal-attributes": ({"mt.sender.k8s.node.name": "other", "mt.no_pod": "true"}, {}),
    }
    daemon = start_daemon([pod(DEV, "127.0.1.1")], trusting)
    for marker, (sent, _) in cases.items():
        push(daemon, signal, marker, UNKNOWN, {**platform, **sent}, user="edge")
    # A known pod cannot choose its node.
    push(daemon, signal, "known", "127.0.1.1", {"k8s.node.name": "other", "mt.no_pod": "true"})
    check_delivery(daemon, backend, {"known": tenant("dev-dc1", "id001", "dev/dc1"), **{marker: PLATFORM for marker in cases}})
    for marker, (_, node) in cases.items():
        assert identity(backend, marker) == {**platform, **node, "k8s.cluster.name": "test", "k8s.pod.ip": UNKNOWN}, marker
    assert identity(backend, "known") == {**NODE, "k8s.namespace.name": DEV, "k8s.pod.name": "app", "k8s.pod.ip": "127.0.1.1"}
    assert not [key for found in backend.resources.values() for key in found if key.startswith("mt.")]


def test_container_logs_carry_their_own_pod(rendered, otelcol, backend, kubernetes, tmp_path):
    """One pod the collector knows, and one that is already gone from the API."""
    pods, ip = tmp_path / "pods", "127.0.1.1"
    uid, other = "00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002"
    known = pod(DEV, ip)
    known["metadata"]["uid"] = uid  # the path of a log file must hold a real one
    kubernetes.pods = [known]
    config = runnable_config(rendered["t-logs"]["config"], tmp_path, backend.server_port, keep=["k8s_attributes"])
    receiver = config["receivers"]["file_log"]
    receiver["include"] = [p.replace("/var/log/pods", str(pods)) for p in receiver["include"]]
    receiver["start_at"] = "beginning"
    config["processors"]["k8s_attributes"].update(wait_for_metadata=True)
    for name, uid in (("app", uid), ("gone", other)):
        directory = pods / f"{DEV}_{name}_{uid}" / "app"
        directory.mkdir(parents=True)
        (directory / "0.log").write_text(f"2026-01-01T00:00:00.000000000Z stdout F {name}\n")
    collector = Collector(otelcol, config, tmp_path, {"KUBECONFIG": str(kubernetes.kubeconfig)})
    route = tenant("dev-dc1", "id001", "dev/dc1")
    check_delivery(collector, backend, {"app": route, "gone": route})
    assert identity(backend, "app") == {**NODE, "k8s.namespace.name": DEV, "k8s.pod.name": "app", "k8s.pod.ip": ip}
    assert identity(backend, "gone") == {**NODE, "k8s.namespace.name": DEV, "k8s.pod.name": "gone"}


def test_kubernetes_events_get_no_pod_or_node(start_daemon, backend):
    """Pushes a log record with the scope of `k8s_objects`, which needs a real Kubernetes API."""
    daemon = start_daemon([pod("kube-system", "127.0.1.1")])
    scope = {"name": "github.com/open-telemetry/opentelemetry-collector-contrib/receiver/k8sobjectsreceiver"}
    post(daemon.port, "logs", {"resourceLogs": [{
        "resource": {"attributes": attributes({"k8s.namespace.name": "kube-system"})},
        "scopeLogs": [{"scope": scope, "logRecords": [{"body": {"stringValue": "event"}}]}],
    }]}, "127.0.1.1")
    check_delivery(daemon, backend, {"event": PLATFORM})
    # The pod comes from the push, which real events do not have.
    assert identity(backend, "event") == {"k8s.namespace.name": "kube-system", "k8s.cluster.name": "test", "k8s.pod.ip": "127.0.1.1", "k8s.pod.name": "app"}


def test_only_recent_kubernetes_events_are_repeated(start_daemon, backend):
    """After a takeover, the receiver sends all events that still exist as ADDED (see docs/design.md)."""
    def otlp(value):
        if isinstance(value, dict):
            return {"kvlistValue": {"values": [{"key": k, "value": otlp(v)} for k, v in value.items()]}}
        return {"stringValue": value} if value is not None else {}

    def event(name, kind="ADDED", created="old", **fields):
        body = {"type": kind, "object": {"metadata": {"name": name, "creationTimestamp": times[created]}, **fields}}
        return {"attributes": attributes({"k8s.resource.name": "events", "event.name": name}), "body": otlp(body)}

    clock = time.time()
    times = {name: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(clock - age)) for name, age in (("old", 60), ("recent", 10))}
    micro = {name: value.replace("Z", ".123456Z") for name, value in times.items()}
    records = [
        event("new", created="recent", deprecatedLastTimestamp=None),
        event("changed", "MODIFIED"),
        event("repeated", deprecatedLastTimestamp=times["recent"]),
        event("series", series={"lastObservedTime": micro["recent"]}),
        event("old", deprecatedLastTimestamp=times["old"]),
        event("old-series", deprecatedLastTimestamp=None, series={"lastObservedTime": micro["old"]}),
    ]
    daemon = start_daemon([pod("kube-system", "127.0.1.1")])
    scope = {"name": "github.com/open-telemetry/opentelemetry-collector-contrib/receiver/k8sobjectsreceiver"}
    post(daemon.port, "logs", {"resourceLogs": [{
        "resource": {"attributes": attributes({"k8s.namespace.name": "kube-system"})},
        "scopeLogs": [{"scope": scope, "logRecords": records}],
    }]}, "127.0.1.1")
    check_delivery(daemon, backend, {name: PLATFORM for name in ("new", "changed", "repeated", "series")})
    assert "failed" not in daemon.log.read_text()


NEAR_MISS = "id001-shop-dve-dc1"


def near_misses(collector):
    """(metric, namespace) of everything that `debug/near-miss` wrote to the collector's log."""
    log = collector.log.read_text()
    assert not re.search(r'"debug/near-miss".*"data points": 0\}', log), "empty report"
    found = re.findall(r"^(\S+)\{(.*)\} \d+$", log, re.M)
    assert all(name.startswith("hostel.near_miss.") for name, _ in found), found
    return {(name.rsplit(".", 1)[-1], labels.removeprefix("namespace=")) for name, labels in found}


def near_miss_values(drop):
    """`drop` is the filter that UPGRADING.md gives as replacement of `action: drop`."""
    values = {"tenantNamespaceSelector": {"nearMiss": {"pattern": "id-?[0-9].*"}}}
    if drop:
        resource, label = (f'IsMatch({a}, "^id-?[0-9]")' for a in ('resource.attributes["k8s.namespace.name"]', 'datapoint.attributes["namespace"]'))
        step = {"log_conditions": [{"conditions": [resource]}], "metric_conditions": [{"conditions": [f"{resource} or {label}"]}]}
        values["platformDestination"] = {"processors": {"metrics": ["filter/misspelled"], "logs": ["filter/misspelled"]}}
        values["defaultCRConfig"] = {"config": {"processors": {"filter/misspelled": step}}}
    return values


@pytest.fixture(params=["report", "drop"])
def near_miss(request, tmp_path):
    """The config with a near-miss pattern, and the route of data from such namespaces."""
    overlay = near_miss_values(drop=request.param == "drop")
    directory = tmp_path / "near-miss"
    directory.mkdir()
    specs = collectors(helm_template(VALUES, values=overlay, tmp_path=directory))
    return specs, PLATFORM if request.param == "report" else DROPPED


@pytest.mark.parametrize("name", ["t-daemon", "t-logs"])
def test_near_miss_config_is_valid(near_miss, otelcol, tmp_path, name):
    test_full_config_is_valid(near_miss[0], otelcol, tmp_path, name)


def test_near_miss_container_logs(near_miss, otelcol, backend, tmp_path):
    specs, route = near_miss
    cases = {**LOG_CASES, "id001-shop-dev-dc1-extra": route, NEAR_MISS: route}
    pods = tmp_path / "pods"
    config = runnable_config(specs["t-logs"]["config"], tmp_path, backend.server_port)
    receiver = config["receivers"]["file_log"]
    receiver["include"] = [p.replace("/var/log/pods", str(pods)) for p in receiver["include"]]
    receiver["start_at"] = "beginning"
    for i, namespace in enumerate(cases):
        directory = pods / f"{namespace}_app-{i}_00000000-0000-0000-0000-00000000000{i}" / "app"
        directory.mkdir(parents=True)
        (directory / "0.log").write_text(f"2026-01-01T00:00:00.000000000Z stdout F {namespace}\n")
    collector = Collector(otelcol, config, tmp_path)
    check_delivery(collector, backend, cases)
    # Tenants and platform namespaces are not reported.
    assert near_misses(collector) == {("logs", "id001-shop-dev-dc1-extra"), ("logs", NEAR_MISS)}


@pytest.mark.parametrize("signal", ["metrics", "logs"])
def test_near_miss_pushed_data(near_miss, start_daemon, backend, signal):
    specs, route = near_miss
    # marker: (source address, resource attributes, expected route)
    cases = {
        "near-miss": ("127.0.1.1", {}, route),
        "tenant": ("127.0.1.2", {}, tenant("dev-dc1", "id001", "dev/dc1")),
        "platform": ("127.0.1.3", {}, PLATFORM),
        "near-miss-claims-platform": ("127.0.1.1", {"k8s.namespace.name": "kube-system"}, route),
        "unknown-claims-near-miss": (UNKNOWN, {"k8s.namespace.name": NEAR_MISS}, DROPPED),
    }
    daemon = start_daemon([pod(NEAR_MISS, "127.0.1.1"), pod(DEV, "127.0.1.2"), pod("kube-system", "127.0.1.3")], specs)
    for marker, (source, resource, _) in cases.items():
        push(daemon, signal, marker, source, resource)
    check_delivery(daemon, backend, {marker: route for marker, (_, _, route) in cases.items()})
    assert near_misses(daemon) == {("logs" if signal == "logs" else "datapoints", NEAR_MISS)}


def test_near_miss_namespace_label_of_scraped_metrics(near_miss, otelcol, backend, tmp_path):
    specs, route = near_miss
    cases = {NEAR_MISS: route, DEV: tenant("dev-dc1", "id001", "dev/dc1"), "kube-system": PLATFORM, "": PLATFORM}
    collector = scrape_by_namespace_label(specs, otelcol, backend, tmp_path, cases)
    assert near_misses(collector) == {("datapoints", NEAR_MISS)}


def test_dropped_near_misses_are_counted(start_daemon, backend, tmp_path):
    overlay = near_miss_values(drop=True)
    daemon = start_daemon([pod(NEAR_MISS, "127.0.1.1")], collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path)))
    for signal in ("logs", "metrics"):
        push(daemon, signal, "near-miss", "127.0.1.1")
    patterns = [
        rf'^otelcol_processor_filter_{counter}_filtered\S*{{[^}}]*filter="filter/misspelled"[^}}]*}} 1$'
        for signal, counter in (("logs", "logs"), ("metrics", "datapoints"))
    ] + [r'^otelcol_exporter_sent_metric_points\S*{[^}]*exporter="debug/near-miss"[^}]*} [12]$']

    def counted():
        with urllib.request.urlopen(f"http://127.0.0.1:{daemon.telemetry}/metrics", timeout=10) as response:
            metrics = response.read().decode()
        return all(re.search(pattern, metrics, re.M) for pattern in patterns)

    daemon.wait(counted)
    check_delivery(daemon, backend, {"near-miss": DROPPED})


STEPS = {"defaultCRConfig": {"config": {"processors": {
    "transform/schema": {"error_mode": "propagate", "log_statements": [{"context": "log", "statements": [
        'set(log.body, Concat([log.attributes["hostel.tenant"], log.attributes["hostel.namespace"], log.attributes["hostel.env"], log.body], " "))']}],
        "metric_statements": [{"context": "datapoint", "statements": [
        'set(datapoint.attributes["marker"], Concat([datapoint.attributes["hostel.tenant"], datapoint.attributes["hostel.namespace"], datapoint.attributes["hostel.env"], datapoint.attributes["marker"]], " "))']}]},
    # Tries to pass the data off as that of another tenant.
    "transform/forge": {"error_mode": "propagate", **{f"{signal}_statements": [{"context": context, "statements": [
        f'set({context}.attributes["hostel.tenant"], "id999")', 'set(resource.attributes["k8s.namespace.name"], "kube-system")']}]
        for signal, context in (("log", "log"), ("metric", "datapoint"))}},
    "filter/unwanted": {"error_mode": "propagate", "log_conditions": [{"conditions": ['log.body == "unwanted"']}],
                        "metric_conditions": [{"conditions": ['datapoint.attributes["marker"] == "unwanted"']}]},
}}}}


@pytest.mark.parametrize("signal", ["metrics", "logs"])
def test_processors_of_a_destination(start_daemon, backend, tmp_path, signal):
    """They see the tenant, apply to their destination only, and cannot change where data goes."""
    def destination(env, *steps):
        exporter = {"name": "x", "type": "otlp_http", "endpoint": f"http://capture.invalid/{env}"}
        return {"name": env, "match": {"env": env}, "processors": {signal: list(steps)}, "exporters": {signal: [exporter]}}

    overlay = {**STEPS, "platformDestination": {"processors": {signal: ["filter/unwanted"]}},
               "tenantDestinations": [destination("dev", "filter/unwanted", "transform/schema", "transform/forge"), destination("prod")]}
    ips = pods_by_namespace([DEV, PROD, "kube-system"])
    daemon = start_daemon([pod(namespace, ip) for namespace, ip in ips.items()], collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path)))
    for ip in ips.values():
        push(daemon, signal, "unwanted", ip)
    for namespace, ip in ips.items():
        push(daemon, signal, f"from-{namespace}", ip)
    check_delivery(daemon, backend, {
        f"id001 {DEV} dev from-{DEV}": tenant("dev", "id001", "dev/dc1"),
        f"from-{PROD}": tenant("prod", "id002", "prod/dc1"),
        "unwanted": tenant("prod", "id002", "prod/dc1"),
        "from-kube-system": PLATFORM,
    })


@pytest.mark.parametrize("last", [["queue_batch"], []])
@pytest.mark.parametrize("signal", ["metrics", "logs"])
def test_own_processors_cannot_hide_the_tenant(start_daemon, backend, tmp_path, signal, last):
    """Tenant data must not reach the platform backend because a processor renames the namespace."""
    rename = ['set(resource.attributes["ns"], resource.attributes["k8s.namespace.name"])', 'delete_key(resource.attributes, "k8s.namespace.name")']
    step = {f"{kind}_statements": [{"context": "resource", "statements": rename}] for kind in ("log", "metric")}
    overlay = {"collectors": {"daemon": {"config": {
        "processors": {"transform/rename": step},
        "service": {"pipelines": {signal: {"processors": ["memory_limiter", "resourcedetection/env", "transform/rename", *last]}}},
    }}}}
    ips = pods_by_namespace([DEV, "kube-system"])
    daemon = start_daemon([pod(namespace, ip) for namespace, ip in ips.items()], collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path)))
    for namespace, ip in ips.items():
        push(daemon, signal, namespace, ip)
    check_delivery(daemon, backend, {DEV: tenant("dev-dc1", "id001", "dev/dc1"), "kube-system": PLATFORM})
    assert "k8s.namespace.name" not in backend.resources[DEV]  # the processor did run


def test_platform_processors_cannot_hide_misspelled_names(start_daemon, backend, tmp_path):
    overlay = {**near_miss_values(drop=False), **STEPS, "platformDestination": {"processors": {"logs": ["transform/forge"]}}}
    daemon = start_daemon([pod(NEAR_MISS, "127.0.1.1")], collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path)))
    push(daemon, "logs", "near-miss", "127.0.1.1")
    check_delivery(daemon, backend, {"near-miss": PLATFORM})
    assert near_misses(daemon) == {("logs", NEAR_MISS)}


def label_values(**selector):
    """The values of the other tests, with labels for all variables of the pattern."""
    labels = {"tenant": "hostel.io/tenant", "env": "hostel.io/env", "dc": "hostel.io/dc"}
    return {"tenantNamespaceSelector": {"labels": labels, **selector}}


def labels(tenant, env="dev", dc="dc1"):
    values = {"hostel.io/tenant": tenant, "hostel.io/env": env, "hostel.io/dc": dc}
    return {key: value for key, value in values.items() if value is not None}


# Namespaces and their labels. A pattern-only name needs none.
LABELED = {
    "shop": labels("acme"),
    "pay": labels("bank", env="prod"),
    "incomplete": labels("acme", env=None),
    "empty": labels(""),
    "elsewhere": labels("acme", dc="dc2"),
    "env-only": labels(None),
    DEV: {},
    PROD: labels("mallory", env="dev"),  # the name wins
    "kube-system": {},
    "hostel": {},
}
SHOP, PAY = tenant("dev-dc1", "acme", "dev/dc1"), tenant("prod-dc1", "bank", "prod/dc1")
LABEL_ROUTES = {
    "shop": SHOP, "pay": PAY, "incomplete": DROPPED, "empty": DROPPED, "elsewhere": DROPPED, "env-only": PLATFORM,
    DEV: tenant("dev-dc1", "id001", "dev/dc1"), PROD: tenant("prod-dc1", "id002", "prod/dc1"), "kube-system": PLATFORM,
}


@pytest.fixture(scope="session")
def labeled(tmp_path_factory):
    return collectors(helm_template(VALUES, values=label_values(), tmp_path=tmp_path_factory.mktemp("labels")))


@pytest.fixture(scope="session")
def labels_only(tmp_path_factory):
    """No pattern: only the label makes a namespace that of a tenant."""
    return collectors(helm_template(VALUES, values=label_values(pattern=""), tmp_path=tmp_path_factory.mktemp("labels-only")))


@pytest.mark.parametrize("name", ["t-daemon", "t-logs"])
def test_label_config_is_valid(labeled, labels_only, otelcol, tmp_path, name):
    for number, specs in enumerate((labeled, labels_only)):
        directory = tmp_path / str(number)
        directory.mkdir()
        test_full_config_is_valid(specs, otelcol, directory, name)


def container_logs(specs, otelcol, backend, kubernetes, tmp_path, cases):
    pods = tmp_path / "pods"
    config = runnable_config(specs["t-logs"]["config"], tmp_path, backend.server_port, keep=["k8s_attributes"])
    receiver = config["receivers"]["file_log"]
    receiver["include"] = [p.replace("/var/log/pods", str(pods)) for p in receiver["include"]]
    receiver["start_at"] = "beginning"
    for i, name in enumerate(cases):
        directory = pods / f"{name}_app-{i}_00000000-0000-0000-0000-0000000000{i:02}" / "app"
        directory.mkdir(parents=True)
        (directory / "0.log").write_text(f"2026-01-01T00:00:00.000000000Z stdout F {name}\n")
    check_delivery(Collector(otelcol, config, tmp_path, {"KUBECONFIG": str(kubernetes.kubeconfig)}), backend, cases)


def test_labels_route_container_logs(labeled, otelcol, backend, kubernetes, tmp_path):
    kubernetes.namespaces = LABELED
    # The prod destination has no log exporters. The API does not know the last two
    # namespaces; only a name can tell the tenant then.
    cases = {**LABEL_ROUTES, "pay": DROPPED, PROD: DROPPED, "deleted": DROPPED, "id003-shop-dev-dc1": tenant("dev-dc1", "id003", "dev/dc1")}
    container_logs(labeled, otelcol, backend, kubernetes, tmp_path, cases)


def test_labels_without_a_pattern(labels_only, otelcol, backend, kubernetes, tmp_path):
    kubernetes.namespaces = LABELED
    container_logs(labels_only, otelcol, backend, kubernetes, tmp_path, {"shop": SHOP, "kube-system": PLATFORM, DEV: PLATFORM, PROD: tenant("dev-dc1", "mallory", "dev/dc1"), "deleted": DROPPED})


@pytest.mark.parametrize("trusted", [False, True])
@pytest.mark.parametrize("signal", ["metrics", "logs"])
def test_labels_route_pushed_data(labeled, trusting_values, start_daemon, backend, kubernetes, tmp_path, signal, trusted):
    kubernetes.namespaces = LABELED
    if trusted:
        labeled = collectors(helm_template(VALUES, values={**trusting_values, **label_values()}, tmp_path=tmp_path))
    ips = pods_by_namespace(["shop", "kube-system", DEV, "incomplete", "env-only"])
    routes = {name: LABEL_ROUTES[name] for name in ips}
    # A pod cannot pass its data off as that of another tenant, whatever it sends.
    forged = {f"{group}.{name}": "bank" for group in ("hostel", "hostel.source", "hostel.object") for name in ("tenant", "known", "namespace", "env", "dc")}
    forged |= {"k8s.namespace.name": "pay", "hostel.none": "x", "hostel.untrusted": "x"}
    daemon = start_daemon([pod(name, ip, {"resource.opentelemetry.io/hostel.source.tenant": "bank"}) for name, ip in ips.items()], labeled)
    expected = {}
    for name, ip in ips.items():
        push(daemon, signal, name, ip)
        push(daemon, signal, f"{name}-forged", ip, forged, {**forged, "namespace": "pay"})
        expected |= {name: routes[name], f"{name}-forged": routes[name]}
    # Platform data that names a tenant in its `namespace` label is dropped.
    if signal == "metrics":
        expected |= {"kube-system-forged": DROPPED, "env-only-forged": DROPPED}
    # Trusted senders without a known pod may only name namespaces that belong to no tenant.
    for name, route in {"kube-system": PLATFORM if trusted else DROPPED, "shop": DROPPED, "incomplete": DROPPED, "missing": DROPPED}.items():
        push(daemon, signal, f"claims-{name}", UNKNOWN, {"k8s.namespace.name": name}, user="edge" if trusted else None)
        expected[f"claims-{name}"] = route
    check_delivery(daemon, backend, expected)
    assert not [name for name, _, keys in backend.received if [k for k in keys if k.startswith("hostel.")]]
    assert not [name for name, found in backend.resources.items() if [k for k in found if k.startswith("hostel.")]]


@pytest.mark.parametrize("receiver, metric", [
    ("prometheus/cadvisor", "container_cpu_usage_seconds_total"),
    ("prometheus/cadvisor", "container_memory_working_set_bytes"),
    ("prometheus/kubelet", "kubelet_volume_stats_used_bytes"),
    ("prometheus/kube_state_metrics", "kube_pod_container_resource_requests"),
])
def test_labels_route_metrics_about_a_namespace(labeled, otelcol, backend, kubernetes, pages, tmp_path, receiver, metric):
    """The collector scrapes them itself; the `namespace` label tells whose container it is."""
    kubernetes.namespaces = LABELED
    cases = {**LABEL_ROUTES, "deleted": DROPPED}
    page = f"# TYPE {metric} gauge\n" + "".join(f'{metric}{{marker="{name}",namespace="{name}",pod="app",container="app"}} 1\n' for name in cases)
    page += f'{metric}{{marker="node"}} 1\n'
    config = runnable_config(labeled["t-daemon"]["config"], tmp_path, backend.server_port, keep=["k8s_attributes", receiver])
    config["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{free_port()}"}}
    for job in config["receivers"][receiver]["config"]["scrape_configs"]:
        path = job.get("metrics_path", "/metrics")
        pages.pages[path] = page
        for key in ("kubernetes_sd_configs", "relabel_configs", "authorization", "tls_config", "bearer_token_file"):
            job.pop(key, None)
        job.update(scheme="http", scrape_interval="1s", scrape_timeout="1s", static_configs=[{"targets": [f"127.0.0.1:{pages.server_port}"]}])
    collector = Collector(otelcol, config, tmp_path, {"KUBECONFIG": str(kubernetes.kubeconfig)})
    check_delivery(collector, backend, {**cases, "node": PLATFORM}, repeated=True)


def test_data_without_a_tenant_value_is_counted(labeled, start_daemon, backend, kubernetes):
    kubernetes.namespaces = LABELED
    daemon = start_daemon([pod("incomplete", "127.0.1.1"), pod("missing", "127.0.1.2")], labeled)
    for signal in ("logs", "metrics"):
        push(daemon, signal, "a", "127.0.1.1")
        push(daemon, signal, "b", "127.0.1.2")
    with urllib.request.urlopen(f"http://127.0.0.1:{daemon.telemetry}/metrics", timeout=10) as response:
        metrics = response.read().decode()
    for signal, counter in (("logs", "logs"), ("metrics", "datapoints")):
        for reason in ("incomplete", "unknown"):
            pattern = rf'^otelcol_processor_filter_{counter}_filtered\S*{{[^}}]*filter="filter/tenant-{reason}-{signal}"[^}}]*}} 1$'
            assert re.search(pattern, metrics, re.M), pattern
    check_delivery(daemon, backend, {"a": DROPPED, "b": DROPPED})


def test_near_misses_leave_out_labeled_tenants(start_daemon, backend, kubernetes, tmp_path):
    values = label_values(pattern="", nearMiss={"pattern": "sho.*"})
    kubernetes.namespaces = {"shop": labels("acme"), "shoes": {}}
    daemon = start_daemon([pod("shop", "127.0.1.1"), pod("shoes", "127.0.1.2")], collectors(helm_template(VALUES, values=values, tmp_path=tmp_path)))
    push(daemon, "logs", "shop", "127.0.1.1")
    push(daemon, "logs", "shoes", "127.0.1.2")
    check_delivery(daemon, backend, {"shop": SHOP, "shoes": PLATFORM})
    assert near_misses(daemon) == {("logs", "shoes")}


def test_labels_can_only_add_values_to_the_name(start_daemon, backend, kubernetes, tmp_path):
    """The name gives the tenant, a label the environment."""
    values = {"tenantNamespaceSelector": {"pattern": "(?P<tenant>id[0-9]{3})-.+", "labels": {"env": "hostel.io/env", "dc": "hostel.io/dc"}}}
    kubernetes.namespaces = {"id001-shop": labels(None), "id002-shop": {}, "shop": labels("acme")}
    ips = pods_by_namespace([*kubernetes.namespaces, "unlisted"])
    daemon = start_daemon([pod(name, ip) for name, ip in ips.items()], collectors(helm_template(VALUES, values=values, tmp_path=tmp_path)))
    for name, ip in ips.items():
        push(daemon, "logs", name, ip)
    check_delivery(daemon, backend, {"id001-shop": tenant("dev-dc1", "id001", "dev/dc1"), "id002-shop": DROPPED, "shop": PLATFORM, "unlisted": PLATFORM})
