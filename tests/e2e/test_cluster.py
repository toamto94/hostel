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
import urllib.parse
import urllib.request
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


def loki_resources(verify, env, org, query):
    """Pod and node attributes of the matching log lines of the last five minutes, without duplicates."""
    keys = ("k8s_pod_name", "k8s_pod_ip", "k8s_node_name", "k8s_node_ip", "k8s_node_uid", "host_name")
    parameters = {"query": query, "limit": 1000, "start": (time.time_ns() - 300 * 10**9)}
    request = urllib.request.Request(f"{verify.ENDPOINTS['loki', env]}/api/v1/query_range?{urllib.parse.urlencode(parameters)}", headers={"X-Scope-OrgID": org})
    with verify.opener.open(request, timeout=20) as response:
        streams = json.load(response)["data"]["result"]
    return {tuple(s["stream"].get(k) for k in keys) for s in streams}


def test_data_names_its_own_pod(verify, new_tenant):
    """Logs and metrics carry the address of their own pod, and events no pod or node."""
    expected = {(p["metadata"]["name"], p["status"]["podIP"], p["spec"]["nodeName"]) for p in pods("-n", NEW, "-l", "app=probe")}
    # The first lines of a new pod can arrive before its address is known.
    early = {(name, None, node) for name, _, node in expected}
    names = "|".join(name for name, _, _ in expected)  # leaves out the pods of a previous run
    stream = f'{{k8s_namespace_name="{NEW}"}}'

    def wait_for(read, wanted):
        deadline = time.monotonic() + 90
        while not wanted <= (found := read()):
            assert time.monotonic() < deadline, f"missing: {wanted - found}"
            time.sleep(5)
        return found

    for source in ("stdout", "otlp"):
        query = f'{stream} | k8s_pod_name=~"{names}" |= "source={source}"'
        found = wait_for(lambda: {row[:3] for row in loki_resources(verify, "dev", ORG, query)}, expected)
        assert found <= expected | early, source
    events = f'{stream} | k8s_resource_name="events"'
    nothing = {(None,) * 6}
    assert wait_for(lambda: loki_resources(verify, "dev", ORG, events), nothing) == nothing
    query = f'count by (k8s_pod_ip) (last_over_time(target_info{{k8s_pod_name=~"{names}"}}[$window]))'
    addresses = {ip for _, ip, _ in expected}
    assert wait_for(lambda: verify.namespaces("mimir", "dev", ORG, "k8s_pod_ip", query), addresses) == addresses


HOSTILE, VICTIM = "id002-blog-dev", "id001-shop-dev"


def forged_script(claims, namespace, trusted=False):
    """Shell script that keeps pushing one log record and one gauge per set of claimed attributes.

    With `trusted`, it uses the receiver and the password from hostel-values.yaml.
    """
    credentials, port = ("-u edge:kind-test ", 4319) if trusted else ("", 4318)
    url = f"http://hostel-daemon-collector.hostel.svc.cluster.local:{port}/v1"
    lines = []
    for case, claimed in claims.items():
        resource = {"attributes": [{"key": k, "value": {"stringValue": v}} for k, v in claimed.items()]}
        labels = [{"key": k, "value": {"stringValue": v}} for k, v in {"case": case, "probe_ns": namespace}.items()]
        logs = {"resourceLogs": [{"resource": resource, "scopeLogs": [{"logRecords": [
            {"timeUnixNano": "NOW", "body": {"stringValue": f"hostel-probe source=forged-{case} probe_ns={namespace}"}}]}]}]}
        metrics = {"resourceMetrics": [{"resource": resource, "scopeMetrics": [{"metrics": [{"name": "hostel_probe_forged", "gauge": {"dataPoints": [
            {"timeUnixNano": "NOW", "asDouble": 1, "attributes": labels}]}}]}]}]}
        for signal, body in (("logs", logs), ("metrics", metrics)):
            lines.append(f"echo '{json.dumps(body)}' | sed \"s/NOW/$(date +%s)000000000/\" | "
                         f"curl {credentials}-sS -o /dev/null -w '{case} {signal} %{{http_code}}\\n' --max-time 5 -H 'Content-Type: application/json' -d @- {url}/{signal}")
    return "while true; do\n" + "\n".join(lines) + "\nsleep 5\ndone\n"


def test_pods_cannot_pose_as_another_tenant(verify):
    """Data of a pod that claims another tenant's identity stays with its own tenant."""
    victim = pods("-n", VICTIM, "-l", "app=probe")[0]
    name, uid, ip, node = victim["metadata"]["name"], victim["metadata"]["uid"], victim["status"]["podIP"], victim["spec"]["nodeName"]
    claims = {
        "none": {},  # the pod's annotation claims the namespace
        "namespace": {"k8s.namespace.name": VICTIM},
        "uid": {"k8s.pod.uid": uid},
        "ip": {"k8s.pod.ip": ip},
        "name": {"k8s.pod.name": name, "k8s.namespace.name": VICTIM},
    }

    def hostile(pod_name, namespace, claims, **spec):
        # On the victim's node: a collector only knows the pods of its own node.
        return {
            "apiVersion": "v1", "kind": "Pod",
            "metadata": {"name": pod_name, "namespace": namespace, "annotations": {"resource.opentelemetry.io/k8s.namespace.name": VICTIM}},
            "spec": {"nodeName": node, "terminationGracePeriodSeconds": 1, **spec, "containers": [
                {"name": "otlp", "image": "curlimages/curl:8.24.0", "command": ["sh", "-c", forged_script(claims, namespace)]}]},
        }

    # A host-network pod shares the node's address, so the collector cannot identify it.
    host_claims = {f"host-{case}": claimed for case, claimed in claims.items()}
    manifests = [
        hostile("hostile", HOSTILE, claims),
        hostile("hostile-host", "shared-tools", host_claims, hostNetwork=True, dnsPolicy="ClusterFirstWithHostNet"),
    ]

    def found(case, env, org):
        query = f'count by (probe_ns) (last_over_time(hostel_probe_forged{{case="{case}"}}[$window]))'
        return {
            "logs": verify.namespaces("loki", env, org, "probe_ns", verify.probe_logs(f"forged-{case}")),
            "metrics": verify.namespaces("mimir", env, org, "probe_ns", query),
        }

    try:
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump_all(manifests))
        for namespace, pod_name in ((HOSTILE, "hostile"), ("shared-tools", "hostile-host")):
            kubectl("-n", namespace, "wait", "--for=condition=Ready", f"pod/{pod_name}", "--timeout=300s")
        own = {"logs": {HOSTILE}, "metrics": {HOSTILE}}
        deadline = time.monotonic() + 180
        while missing := [case for case in claims if found(case, "dev", "id002") != own]:
            assert time.monotonic() < deadline, f"no data from the hostile pod: {missing}"
            time.sleep(5)
        time.sleep(10)  # a leak could arrive later than the pod's own data
        # The host-network pod did reach a collector.
        assert "host-uid logs 200" in kubectl("-n", "shared-tools", "logs", "hostile-host")
        nothing = {"logs": set(), "metrics": set()}
        leaks = [
            (case, env, org)
            for case in (*claims, *host_claims)
            for env in ("dev", "prod")
            for org in verify.ORGS
            if (case in host_claims or (env, org) != ("dev", "id002")) and found(case, env, org) != nothing
        ]
        assert leaks == []
    finally:
        for namespace, pod_name in ((HOSTILE, "hostile"), ("shared-tools", "hostile-host")):
            kubectl("-n", namespace, "delete", "pod", pod_name, "--ignore-not-found", "--wait=false")


def test_new_pods_cannot_forge_platform_data(verify):
    """New tenant pods push before the collector knows them and claim a platform namespace."""
    node = pods("-n", VICTIM, "-l", "app=probe")[0]["spec"]["nodeName"]
    # The collector counts a push as refused if its sender gives up, and the test of
    # HostelCollectorShortOfMemory looks at that counter. So they stop before they are deleted,
    # and wait long enough for the answer if the machine is busy.
    script = forged_script({"new-pod": {"k8s.namespace.name": "kube-system"}}, HOSTILE)
    script = script.replace("while true", "for i in $(seq 10)").replace("sleep 5", "sleep 0.1").replace("--max-time 5", "--max-time 60") + "touch /tmp/done\nexec sleep 3600\n"
    names = [f"new-{i}" for i in range(20)]
    manifests = [
        {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": HOSTILE},
         "spec": {"nodeName": node, "terminationGracePeriodSeconds": 1, "containers": [
             {"name": "otlp", "image": "curlimages/curl:8.24.0", "command": ["sh", "-c", script],
              "readinessProbe": {"exec": {"command": ["cat", "/tmp/done"]}, "periodSeconds": 2}}]}}
        for name in names
    ]
    query = 'count by (probe_ns) (last_over_time(hostel_probe_forged{case="new-pod"}[$window]))'

    def found(env, org):
        return verify.namespaces("loki", env, org, "probe_ns", verify.probe_logs("forged-new-pod")) | verify.namespaces("mimir", env, org, "probe_ns", query)

    try:
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump_all(manifests))
        kubectl("-n", HOSTILE, "wait", "--for=condition=Ready", *(f"pod/{name}" for name in names), "--timeout=300s")
        deadline = time.monotonic() + 180
        while found("dev", "id002") != {HOSTILE}:
            assert time.monotonic() < deadline, "no data from the new pods"
            time.sleep(5)
        kubectl("-n", HOSTILE, "delete", "pod", *names, "--wait=false")
        time.sleep(15)  # forged data could arrive later than the pods' own data
        assert found("prod", "platform") == set()
    finally:
        kubectl("-n", HOSTILE, "delete", "pod", *names, "--ignore-not-found", "--wait=false")


def test_host_network_pods_name_only_the_node_they_sent(verify):
    """The collector does not know the sender, so it must not add its own node."""
    name, namespace = "host-sender", "shared-tools"
    node = pods("-n", namespace, "-l", "app=probe")[0]["spec"]["nodeName"]
    claims = {
        "node-unnamed": {"k8s.namespace.name": namespace},
        "node-named": {"k8s.namespace.name": namespace, "k8s.node.name": node},
    }
    pod = {
        "apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": namespace},
        "spec": {"nodeName": node, "terminationGracePeriodSeconds": 1, "hostNetwork": True, "dnsPolicy": "ClusterFirstWithHostNet", "containers": [
            {"name": "otlp", "image": "curlimages/curl:8.24.0", "command": ["sh", "-c", forged_script(claims, namespace, trusted=True)]}]},
    }

    def nodes(case):
        query = f'{{k8s_namespace_name="{namespace}"}} |= "source=forged-{case} "'
        # Leaves out the pod name and address.
        return {row[2:] for row in loki_resources(verify, "prod", "platform", query)}

    try:
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump(pod))
        expected = {"node-unnamed": {(None,) * 4}, "node-named": {(node, None, None, node)}}
        deadline = time.monotonic() + 180
        while not all(found := {case: nodes(case) for case in claims}.values()):
            assert time.monotonic() < deadline, f"no data from the host-network pod: {found}"
            time.sleep(5)
        assert {case: nodes(case) for case in claims} == expected
    finally:
        kubectl("-n", namespace, "delete", "pod", name, "--ignore-not-found", "--wait=false")


PLATFORM = "shared-tools"
LABELED = "orders"  # a tenant because of its label
POLICY_BINDING = "validatingadmissionpolicybinding/hostel-platform-monitors"


def monitored_app(namespace):
    """A pod without scrape annotations, its Service, and a ServiceMonitor with the platform label."""
    name, labels = "monitored", {"app": "monitored"}
    # The page also claims to be of another tenant, in both places that could count.
    metric = (
        f'# TYPE hostel_probe_monitored gauge\nhostel_probe_monitored{{probe_ns="{namespace}"}} 1\n'
        f'# TYPE hostel_probe_claimed gauge\nhostel_probe_claimed{{probe_ns="{namespace}",namespace="{VICTIM}"}} 1\n'
        f'# TYPE target_info gauge\ntarget_info{{"k8s.namespace.name"="{VICTIM}"}} 1\n'
    )
    app = [
        {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": name, "namespace": namespace, "labels": labels},
         "spec": {"terminationGracePeriodSeconds": 1, "containers": [
             {"name": "app", "image": "busybox:1.38.0", "env": [{"name": "METRIC", "value": metric}],
              "command": ["sh", "-c", 'mkdir /tmp/www; printf "%s" "$METRIC" > /tmp/www/metrics.txt; exec httpd -f -p 8080 -h /tmp/www']}]}},
        {"apiVersion": "v1", "kind": "Service", "metadata": {"name": name, "namespace": namespace, "labels": labels},
         "spec": {"selector": labels, "ports": [{"name": "metrics", "port": 8080}]}},
    ]
    monitor = {
        "apiVersion": "monitoring.coreos.com/v1", "kind": "ServiceMonitor",
        "metadata": {"name": name, "namespace": namespace, "labels": {"hostel.io/scrape": "platform"}},
        "spec": {"selector": {"matchLabels": labels}, "endpoints": [{"port": "metrics", "path": "/metrics.txt", "interval": "10s", "honorLabels": True}]},
    }
    return app, monitor


def test_platform_monitors_ignore_tenants(verify):
    """A labelled ServiceMonitor works in platform namespaces only, even without the admission policy."""
    binding = json.loads(kubectl("get", POLICY_BINDING, "-o", "json"))
    binding["metadata"] = {k: binding["metadata"][k] for k in ("name", "labels", "annotations")}
    platform_app, platform_monitor = monitored_app(PLATFORM)
    tenants = {namespace: monitored_app(namespace) for namespace in (HOSTILE, LABELED)}
    tenant_apps = [o for app, _ in tenants.values() for o in app]
    query = "count by (probe_ns) (last_over_time(hostel_probe_monitored[$window]))"
    claimed = "count by (probe_ns) (last_over_time(hostel_probe_claimed[$window]))"

    def create_monitor(monitor):
        """Returns the error, or "" if the monitor was created."""
        try:
            kubectl("create", "-f", "-", stdin=yaml.safe_dump(monitor))
        except subprocess.CalledProcessError as error:
            return error.stderr
        return ""

    try:
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump_all(platform_app + tenant_apps))
        for _, monitor in tenants.values():
            assert "reserved for platform namespaces" in create_monitor(monitor)

        # As if the monitor were older than the policy.
        kubectl("delete", POLICY_BINDING)
        deadline = time.monotonic() + 60
        for _, monitor in tenants.values():
            while error := create_monitor(monitor):
                assert "reserved for platform namespaces" in error and time.monotonic() < deadline, error
                time.sleep(1)
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump(platform_monitor))

        deadline = time.monotonic() + 180
        while verify.namespaces("mimir", "prod", "platform", "probe_ns", query) != {PLATFORM}:
            assert time.monotonic() < deadline, "no data from the platform ServiceMonitor"
            time.sleep(5)
        time.sleep(45)  # at least one more scrape and target refresh for the tenant's monitor
        found = {(env, org): verify.namespaces("mimir", env, org, "probe_ns", query) for env in ("dev", "prod") for org in verify.ORGS}
        assert {k: v for k, v in found.items() if v} == {("prod", "platform"): {PLATFORM}}
        leaks = {(env, org): verify.namespaces("mimir", env, org, "probe_ns", claimed) for env in ("dev", "prod") for org in verify.ORGS}
        assert not any(leaks.values()), leaks

        # With the policy back, the tenant can still remove the label.
        kubectl("create", "-f", "-", stdin=yaml.safe_dump(binding))
        for namespace in tenants:
            kubectl("-n", namespace, "label", "servicemonitor", "monitored", "hostel.io/scrape-")
    finally:
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump(binding))
        for namespace in (PLATFORM, *tenants):
            kubectl("-n", namespace, "delete", "servicemonitor,service,pod", "monitored", "--ignore-not-found", "--wait=false")


def test_collectors_have_the_permissions_they_need_and_no_more():
    accounts = ["hostel-daemon-collector", "hostel-logs-collector", "hostel-daemon-targetallocator"]
    for account in accounts:
        user = f"--as=system:serviceaccount:hostel:{account}"
        for request in (["get", "secrets"], ["get", "nodes", "--subresource=proxy"], ["update", "leases", "-n", "kube-system"], ["delete", "leases", "-n", "hostel"]):
            answer = subprocess.run(["kubectl", "--context", "kind-hostel", "auth", "can-i", *request, user], capture_output=True, text=True)
            assert answer.stdout.strip() == "no", (account, request, answer.stderr)
    for pod in pods("-n", "hostel", "-l", "app.kubernetes.io/component=opentelemetry-collector"):
        name = pod["metadata"]["name"]
        denied = [line for line in kubectl("-n", "hostel", "logs", name).splitlines() if "forbidden" in line.lower()]
        assert not denied, (name, denied[:3])


def firing(verify, alert):
    """Label sets for which the expression of an example alert holds, ignoring `for`."""
    groups = yaml.safe_load((KIND.parents[1] / "docs" / "alerts.yaml").read_text())["groups"]
    expression, = [rule["expr"] for group in groups for rule in group["rules"] if rule["alert"] == alert]
    url = f"{verify.ENDPOINTS['mimir', 'prod']}/api/v1/query?" + urllib.parse.urlencode({"query": expression})
    with verify.opener.open(urllib.request.Request(url, headers={"X-Scope-OrgID": "platform"}), timeout=20) as response:
        return [series["metric"] for series in json.load(response)["data"]["result"]]


def collector_errors():
    """The last errors and memory warnings in the logs of the daemon collectors."""
    logs = kubectl("-n", "hostel", "logs", "daemonset/hostel-daemon-collector", "--all-pods", "--prefix", "--tail=-1")
    return "\n".join([line[:1000] for line in logs.splitlines() if "\terror\t" in line or "Memory usage" in line][-20:])


def test_lost_tenant_data_raises_alerts(verify):
    """The collectors' counters reach the platform backend, and the example alerts see the losses."""
    names = {p["metadata"]["name"] for p in pods("-n", "hostel", "-l", "app.kubernetes.io/component=opentelemetry-collector")}
    lost = "otlp_http/tenant-dev-metrics-mimir."  # Ends in the queue of the tenant.
    # Mimir refuses label values of more than 2048 characters.
    body = {"resourceMetrics": [{"scopeMetrics": [{"metrics": [{"name": "hostel_probe_refused", "gauge": {"dataPoints": [
        {"timeUnixNano": "NOW", "asDouble": 1, "attributes": [{"key": "long", "value": {"stringValue": "x" * 3000}}]}]}}]}]}]}
    push = (f"while true; do echo '{json.dumps(body)}' | sed \"s/NOW/$(date +%s)000000000/\" | curl -sS --max-time 5 "
            "-H 'Content-Type: application/json' -d @- http://hostel-daemon-collector.hostel.svc.cluster.local:4318/v1/metrics; sleep 5; done")
    sender = {
        "apiVersion": "v1", "kind": "Pod", "metadata": {"name": "refused", "namespace": HOSTILE},
        "spec": {"terminationGracePeriodSeconds": 1, "containers": [{"name": "otlp", "image": "curlimages/curl:8.24.0", "command": ["sh", "-c", push]}]},
    }

    def wait_for(condition, message):
        deadline = time.monotonic() + 180
        while not condition():
            assert time.monotonic() < deadline, message
            time.sleep(5)

    scraped = 'count by (pod) (last_over_time(up{job=~"(.+/)?hostel-collector"}[1m]) == 1)'
    wait_for(lambda: verify.namespaces("mimir", "prod", "platform", "pod", scraped) >= names, "not every collector is scraped")
    # id003-lab-staging has no destination.
    wait_for(lambda: {a["signal"] for a in firing(verify, "HostelTenantWithoutDestination")} == {"logs", "metrics"}, "no alert for the tenant without a destination")
    # HostelBackendRefusesData may still hold from a run less than 10 minutes ago.
    for alert in ("HostelQueueFull", "HostelQueueFilling", "HostelCollectorShortOfMemory", "HostelCollectorMetricsMissing"):
        assert firing(verify, alert) == [], f"{alert}\n{collector_errors()}"
    try:
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump(sender))
        wait_for(lambda: any(a["exporter"].startswith(lost) for a in firing(verify, "HostelBackendRefusesData")), "no alert for refused data")
    finally:
        kubectl("-n", HOSTILE, "delete", "pod", "refused", "--ignore-not-found", "--wait=false")


def test_misspelled_tenant_namespace_raises_an_alert(verify):
    """`dve` is no environment. The alert may still hold from a run less than 10 minutes ago."""
    namespace = "id001-shop-dve"
    objects = [
        {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": namespace}},
        {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "app", "namespace": namespace},
         "spec": {"terminationGracePeriodSeconds": 1, "containers": [
             {"name": "app", "image": "busybox:1.38.0", "command": ["sh", "-c", "while true; do echo hello; sleep 5; done"]}]}},
    ]
    try:
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump_all(objects))
        deadline = time.monotonic() + 180
        while not firing(verify, "HostelTenantNamespaceMisspelled"):
            assert time.monotonic() < deadline, "no alert for the misspelled namespace"
            time.sleep(5)
    finally:
        kubectl("delete", "namespace", namespace, "--ignore-not-found", "--wait=false")


def test_every_node_is_collected_including_the_control_plane(verify):
    """Container logs, kubelet, cAdvisor and node metrics of every node reach the platform backend."""
    nodes = {n["metadata"]["name"]: n["spec"].get("taints", []) for n in json.loads(kubectl("get", "nodes", "-o", "json"))["items"]}
    assert any(t["key"] == "node-role.kubernetes.io/control-plane" for taints in nodes.values() for t in taints)
    checks = {
        "container logs": ("loki", "k8s_node_name", f"sum by (k8s_node_name) (count_over_time({verify.STREAMS} | k8s_pod_uid != `` [$window]))"),
        **{job: ("mimir", "node", f'count by (node) (last_over_time(up{{job="{job}"}}[$window]) == 1)') for job in ("kubelet", "cadvisor", "node-exporter")},
        "node metrics": ("mimir", "node", "count by (node) (last_over_time(node_memory_MemTotal_bytes[$window]))"),
    }
    deadline = time.monotonic() + 180
    while missing := {name: absent for name, (backend, label, query) in checks.items()
                      if (absent := set(nodes) - verify.namespaces(backend, "prod", "platform", label, query))}:
        assert time.monotonic() < deadline, f"no data: {missing}"
        time.sleep(5)


def test_only_permitted_users_assign_tenants():
    """Both users may change namespaces, but only one may assign a tenant, and only acme."""
    name, tenant_key, env_key = "label-guard", "hostel.test/tenant", "hostel.test/env"
    objects = [
        {"kind": "ClusterRole", "metadata": {"name": f"{name}-edit"}, "rules": [
            {"apiGroups": [""], "resources": ["namespaces", "namespaces/status", "namespaces/finalize"], "verbs": ["*"]}]},
        {"kind": "ClusterRole", "metadata": {"name": f"{name}-assign"}, "rules": [
            {"apiGroups": ["hostel.io"], "resources": ["tenants"], "resourceNames": ["acme"], "verbs": ["assign"]}]},
        *({"kind": "ClusterRoleBinding", "metadata": {"name": f"{name}-{role}"},
           "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": f"{name}-{role}"},
           "subjects": [{"apiGroup": "rbac.authorization.k8s.io", "kind": "User", "name": user} for user in users]}
          for role, users in (("edit", ["editor", "onboarding"]), ("assign", ["onboarding"]))),
    ]

    def denied(user, *args, stdin=None):
        """Whether the policy refused the request; any other error fails the test."""
        try:
            kubectl(f"--as={user}", *args, stdin=stdin)
        except subprocess.CalledProcessError as error:
            assert "needs the permission to assign the tenant" in error.stderr, error.stderr
            return True
        return False

    def label(user, *labels):
        return denied(user, "label", "namespace", name, "--overwrite", *labels)

    try:
        kubectl("apply", "-f", "-", stdin=yaml.safe_dump_all([{"apiVersion": "rbac.authorization.k8s.io/v1", **o} for o in objects]))
        labeled = yaml.safe_dump({"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": name, "labels": {tenant_key: "acme"}}})
        assert denied("editor", "create", "-f", "-", stdin=labeled)
        assert not denied("editor", "create", "namespace", name)
        assert not label("editor", "team=x")
        assert label("editor", f"{tenant_key}=acme")
        assert label("editor", f"{env_key}=dev")
        status = json.dumps({"metadata": {"labels": {tenant_key: "acme"}}})
        assert denied("editor", "patch", "namespace", name, "--subresource=status", "--type=merge", "-p", status)
        assert label("onboarding", f"{tenant_key}=id001")
        assert not label("onboarding", f"{tenant_key}=acme", f"{env_key}=dev")
        assert label("onboarding", f"{tenant_key}=id001")  # may give up acme, but not join id001
        assert not label("editor", "team=y")  # other labels stay free
        assert label("editor", f"{tenant_key}-")
        assert not label("onboarding", f"{tenant_key}-", f"{env_key}-")
        # Whoever may do everything can still do so.
        kubectl("label", "namespace", name, f"{tenant_key}=id001")
    finally:
        kubectl("delete", "namespace", name, "--ignore-not-found", "--wait=false")
        for o in objects:
            kubectl("delete", o["kind"], o["metadata"]["name"], "--ignore-not-found")
