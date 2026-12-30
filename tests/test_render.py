"""Checks on `helm template` output: samples render, bad input fails, config is unchanged."""
import copy
import json
import os
import re

import pytest
import yaml

from conftest import CHART, ROOT, VALUES, collectors, helm_notes, helm_template, readme_examples

GOLDEN = ROOT / "tests" / "golden"
EXPORTER = {"name": "x", "type": "otlp_http", "endpoint": "http://x.invalid"}


@pytest.mark.parametrize("path", sorted((CHART / "ci").glob("*.yaml")), ids=lambda p: p.name)
def test_ci_samples_render(path):
    result = helm_template(path)
    assert result.returncode == 0, result.stderr


def test_readme_quick_start_renders(tmp_path):
    specs = collectors(helm_template(values=readme_examples()[0], tmp_path=tmp_path))
    pipelines = specs["t-daemon"]["config"]["service"]["pipelines"]
    assert {"metrics/platform", "metrics/tenant", "metrics/tenant-dev-dc1"} <= set(pipelines)


def test_install_message_of_the_defaults(tmp_path):
    """A new user should not be warned about something the chart does itself."""
    notes = helm_notes(tmp_path)
    assert notes.startswith("hostel ")
    assert "no destination is configured" in notes
    assert "grpc: t-daemon-collector.obs.svc.cluster.local:4317" in notes
    assert "DEPRECATION" not in notes and "WARNING" not in notes


def test_install_message_names_the_destinations(tmp_path):
    notes = helm_notes(tmp_path, VALUES)
    values = yaml.safe_load(VALUES.read_text())
    for destination in values["tenantDestinations"]:
        assert f"\n    {destination['name']}" in notes
    assert "no destination is configured" not in notes


def test_install_message_reports_old_names_of_the_user(tmp_path):
    pipeline = {"receivers": ["otlp"], "processors": ["memory_limiter"], "exporters": ["debug"]}
    config = {"processors": {"resourcedetection/env": {}}, "service": {"pipelines": {"traces": pipeline}}}
    own = {"enabled": True, "suffix": "own", "config": config}
    notes = helm_notes(tmp_path, values={"collectors": {"own": own}})
    assert notes.count("DEPRECATION") == 1
    assert 'Collector "own": component "resourcedetection/env"' in notes


def test_cert_manager_is_optional(tmp_path):
    """The default install must work on a cluster without cert-manager."""
    issuer = "apiVersion: cert-manager.io/"
    assert issuer not in helm_template().stdout
    enabled = {"opentelemetry-operator": {"admissionWebhooks": {"certManager": {"enabled": True}}}}
    assert issuer in helm_template(values=enabled, tmp_path=tmp_path).stdout


def test_defaults_add_no_multi_tenant_pipelines():
    for spec in collectors(helm_template()).values():
        assert not [p for p in spec["config"]["service"]["pipelines"] if "/" in p]


# First hex digits of the hash that each queue takes.
QUEUES = {"0": "[0-3]", "1": "[4-7]", "2": "[89ab]", "3": "[cdef]"}


def without_queue_copies(config):
    """Checks that the 4 queues of a destination only differ in their number and keeps the first."""
    config = copy.deepcopy(config)
    for section in (config["exporters"], config["service"]["pipelines"]):
        for first in [name for name in section if name.endswith(".0")]:
            for digit in list(QUEUES)[1:]:
                expected = json.dumps(section[first]).replace('.0"', f'.{digit}"')
                assert json.dumps(section.pop(first[:-1] + digit)) == expected
    for connector in config["connectors"].values():
        if "default_pipelines" not in connector:
            routes = [(route["condition"], *route["pipelines"]) for route in connector["table"]]
            pipeline = routes[0][1][:-1]
            assert routes == [(f'IsMatch(otelcol.client.metadata["tenant_queue"][0], "{digits}")', pipeline + q) for q, digits in QUEUES.items()]
            del connector["table"][1:]
    return config


@pytest.mark.parametrize("name", ["t-daemon", "t-logs"])
def test_collector_config_matches_golden(rendered, name):
    """Regenerate with UPDATE_GOLDEN=1 and review the diff."""
    actual = yaml.safe_dump(without_queue_copies(rendered[name]["config"]), width=1000)
    path = GOLDEN / f"{name}.yaml"
    if os.environ.get("UPDATE_GOLDEN"):
        path.write_text(actual)
    assert actual == path.read_text()


@pytest.mark.parametrize(
    "template, expression",
    [
        ("{tenant|upper}", 'ToUpperCase(log.attributes["hostel.tenant"])'),
        ("{namespace | lower}", 'ToLowerCase(log.attributes["hostel.namespace"])'),
        ("{env|upper}/{dc}", 'Concat([ToUpperCase(log.attributes["hostel.env"]), "/", log.attributes["hostel.dc"]], "")'),
    ],
)
def test_templates_can_change_case(tmp_path, template, expression):
    result = helm_template(VALUES, values={"tenantMetadata": {"topic": template}}, tmp_path=tmp_path)
    config = collectors(result)["t-logs"]["config"]
    assert config["processors"]["partitioning/tenant-logs"]["keys"]["topic"] == expression


def test_every_tenant_exporter_sets_tenant_headers(rendered):
    for spec in rendered.values():
        exporters = {k: v for k, v in spec["config"]["exporters"].items() if "/tenant-" in k and not k.startswith("debug/")}
        assert exporters
        for exporter in exporters.values():
            assert exporter["auth"] == {"authenticator": "headers_setter/tenant"}


def test_scrape_jobs_do_not_share_a_name(rendered):
    """Backends keep one `target_info` per job and instance; sharing both gets samples rejected."""
    receivers = rendered["t-daemon"]["config"]["receivers"]
    jobs = [job["job_name"] for name, receiver in receivers.items() if name.startswith("prometheus/") for job in receiver["config"]["scrape_configs"]]
    assert {"kubelet", "cadvisor"} <= set(jobs)
    assert len(jobs) == len(set(jobs))


def test_pod_scrape_keeps_job_without_name_label(rendered):
    """A `replace` rule without a regex sets `job` to "" when the pod has no name label."""
    jobs = rendered["t-daemon"]["config"]["receivers"]["prometheus/pod_annotations"]["config"]["scrape_configs"]
    rules = [r for job in jobs for r in job["relabel_configs"] if r.get("target_label") == "job"]
    assert rules and all(r.get("regex") == "(.+)" for r in rules)


def test_memory_limiter_comes_first(rendered):
    """Also before the processors that presets and the multi-tenant paths put first."""
    for spec in rendered.values():
        for name, pipeline in spec["config"]["service"]["pipelines"].items():
            # Data from the routing connectors has already passed the limiter.
            fed_by_connector = pipeline["receivers"][0].startswith("routing/")
            assert (pipeline["processors"][:1] == ["memory_limiter"]) != fed_by_connector, name


def test_base_pipeline_stays_if_it_has_an_own_debug_exporter(tmp_path):
    pipelines = {"logs": {"exporters": ["debug", "debug/all"]}}
    overlay = {"collectors": {"daemon": {"config": {"exporters": {"debug/all": {}}, "service": {"pipelines": pipelines}}}}}
    config = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-daemon"]["config"]
    assert "logs" in config["service"]["pipelines"]
    assert "metrics" not in config["service"]["pipelines"]


@pytest.mark.parametrize(
    "daemon, expected",
    [
        ({}, [str(512 * 2**20 * 8 // 10)]),
        ({"resources": {"limits": {"memory": "1.5Gi"}}}, [str(int(1.5 * 2**30 * 0.8))]),
        ({"resources": {"limits": {"memory": None}}}, []),  # the operator sets it
        ({"env": [{"name": "GOMEMLIMIT", "value": "100MiB"}]}, ["100MiB"]),
    ],
)
def test_go_memory_limit_follows_the_container_limit(tmp_path, daemon, expected):
    spec = collectors(helm_template(values={"collectors": {"daemon": daemon}}, tmp_path=tmp_path))["t-daemon"]
    assert [e["value"] for e in spec["env"] if e["name"] == "GOMEMLIMIT"] == expected


MONITORS = {"platformMonitors": {"enabled": True}}


def test_collectors_metrics_are_scraped_from_the_same_node(rendered):
    for spec in rendered.values():
        reader, = spec["config"]["service"]["telemetry"]["metrics"]["readers"]
        assert reader["pull"]["exporter"]["prometheus"] == {"host": "0.0.0.0", "port": 8888}
    assert "prometheus/collectors" not in rendered["t-logs"]["config"]["receivers"]
    job, = rendered["t-daemon"]["config"]["receivers"]["prometheus/collectors"]["config"]["scrape_configs"]
    discovery, = job["kubernetes_sd_configs"]
    assert discovery["namespaces"] == {"names": ["obs"]}
    assert discovery["selectors"][0]["field"] == "spec.nodeName=${env:OTEL_K8S_NODE_NAME}"


def documents(result, kind):
    assert result.returncode == 0, result.stderr
    return [d for d in yaml.safe_load_all(result.stdout) if d and d["kind"] == kind]


K8S_LABELDROP = {"action": "labeldrop", "regex": r"k8s\..+"}


def test_platform_monitors_are_off_by_default():
    result = helm_template(VALUES)
    assert documents(result, "ValidatingAdmissionPolicy") == []
    assert "targetAllocator" not in collectors(result)["t-daemon"]


@pytest.mark.parametrize(
    "selector, tenants, others",
    [
        ({"matchType": "regex", "pattern": r"id[0-9]{3}-.+-(dev|prod)"}, ["id001-shop-dev"], ["infra", "xid001-shop-dev", "id001-shop-dev2"]),
        ({"matchType": "prefix", "pattern": "team.a-"}, ["team.a-", "team.a-shop"], ["teamxa-shop", "my-team.a-shop"]),
    ],
)
def test_platform_monitors_exclude_tenants(tmp_path, selector, tenants, others):
    """The admission policy and the scrape rules use the same namespaces as the routing."""
    values = {**MONITORS, "tenantNamespaceSelector": selector, "platformDestination": {"exporters": {"metrics": [EXPORTER]}}}
    result = helm_template(values=values, tmp_path=tmp_path)
    allocator = collectors(result)["t-daemon"]["targetAllocator"]
    assert allocator["allocationStrategy"] == "per-node"
    custom_resources = allocator["prometheusCR"]
    assert custom_resources["serviceMonitorSelector"] == {"matchLabels": {"hostel.io/scrape": "platform"}}
    assert custom_resources["denyFSAccessThroughSMs"] is True
    assert "targetAllocator" not in collectors(result)["t-logs"]

    [policy] = documents(result, "ValidatingAdmissionPolicy")
    [binding] = documents(result, "ValidatingAdmissionPolicyBinding")
    assert binding["spec"]["policyName"] == policy["metadata"]["name"]
    [validation] = policy["spec"]["validations"]
    cel = json.loads(re.search(r'matches\(("(?:[^"\\]|\\.)*")\)', validation["expression"])[1])
    [scrape_class] = custom_resources["scrapeClasses"]
    assert scrape_class["default"] is True
    assert scrape_class["metricRelabelings"] == [K8S_LABELDROP]
    extract, drop = scrape_class["relabelings"]
    for namespace in tenants + others:
        # A monitor name that looks like a tenant namespace must not matter.
        job = f"serviceMonitor/{namespace}/id001-shop-dev/0"
        extracted = re.fullmatch(extract["regex"], job)[1]
        assert bool(re.fullmatch(drop["regex"], extracted)) == (namespace in tenants), namespace
        assert bool(re.search(cel, namespace)) == (namespace in tenants), namespace


def test_platform_monitors_keep_target_allocator_settings(tmp_path):
    allocator = {"replicas": 2, "allocationStrategy": "consistent-hashing", "prometheusCR": {"scrapeInterval": "60s"}}
    overlay = {"platformMonitors": {"enabled": True, "label": "a/b=c"}, "collectors": {"daemon": {"targetAllocator": allocator}}}
    rendered = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-daemon"]["targetAllocator"]
    assert rendered["replicas"] == 2
    assert rendered["allocationStrategy"] == "consistent-hashing"
    assert rendered["prometheusCR"]["scrapeInterval"] == "60s"
    assert rendered["prometheusCR"]["serviceMonitorSelector"] == {"matchLabels": {"a/b": "c"}}


NO_DISK = {"presets": {"temporaryDiskQueue": {"sizeMiB": 0}}}
DISK = {"storage": "file_storage/queue", "sizer": "bytes", "queue_size": 1000 * 2**20}


@pytest.mark.parametrize(
    "exporter, queue, retry",
    [
        ({}, DISK, "1h"),
        ({"config": {"retry_on_failure": {"max_elapsed_time": "2h"}}}, DISK, "2h"),
        # A size without a sizer counts requests and must not be read as bytes.
        ({"config": {"sending_queue": {"queue_size": 50}}}, {"storage": DISK["storage"], "queue_size": 50}, "1h"),
        ({"config": {"sending_queue": {"batch": {"min_size": 9}}}},
         {**DISK, "batch": {"min_size": 9, "sizer": "items"}}, "1h"),
        ({"config": {"sending_queue": {"enabled": False}}}, {"enabled": False}, None),
        ({"type": "kafka"}, DISK, "1h"),
        ({"type": "file"}, None, None),
    ],
)
def test_log_queue_is_on_disk(tmp_path, exporter, queue, retry):
    exporters = {"logs": [{**EXPORTER, **exporter}]}
    overlay = {"collectors": {"daemon": NO_DISK}, "tenantHeaders": {"X-Scope-OrgID": None}, "platformDestination": {"exporters": exporters}, "tenantDestinations": [{"name": "d", "exporters": exporters}]}
    specs = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))
    kind = exporter.get("type", EXPORTER["type"])
    split = kind == EXPORTER["type"] and queue.get("enabled", True)
    for name in (f"{kind}/platform-logs-x", f"{kind}/tenant-d-logs-x" + (".0" if split else "")):
        config = specs["t-logs"]["config"]["exporters"][name]
        actual = config.get("sending_queue")
        if actual and "batch" in actual:
            actual["batch"].pop("partition", None)
        if split and name.endswith(".0"):  # the limit is the total of the 4 queues
            assert actual == {**queue, "queue_size": queue["queue_size"] // 4}
        else:
            assert actual == queue
        assert config.get("retry_on_failure", {}).get("max_elapsed_time") == retry
        assert "storage" not in specs["t-daemon"]["config"]["exporters"][name].get("sending_queue", {})
    on_disk = bool(queue and "storage" in queue)
    assert ("file_storage/queue" in specs["t-logs"]["config"]["service"]["extensions"]) == on_disk
    assert "file_storage/queue" not in specs["t-daemon"]["config"]["extensions"]


def tenant_exporters(tmp_path, signal, exporters, **values):
    overlay = {"tenantDestinations": [{"name": "d", "exporters": {signal: exporters}}], **values}
    config = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-daemon"]["config"]
    return config, {n: e for n, e in config["exporters"].items() if f"/tenant-d-{signal}-" in n}


@pytest.mark.parametrize(
    "queue, size",
    [
        ({"queue_size": 3}, 1),
        # A queue smaller than a batch keeps the collector from starting.
        ({"queue_size": 32000, "sizer": "items", "batch": {"min_size": 9000}}, 9000),
        ({"queue_size": 32000, "sizer": "items", "batch": {}}, 8192),
        ({"queue_size": 32000, "sizer": "bytes", "batch": {"sizer": "items", "min_size": 5000}}, 8000),
        ({"queue_size": 32000, "batch": {"min_size": 5000}}, 8000),
    ],
)
def test_queue_size_is_the_total(tmp_path, queue, size):
    _, exporters = tenant_exporters(tmp_path, "metrics", [{**EXPORTER, "config": {"sending_queue": queue}}])
    assert len(exporters) == 4
    assert {e["sending_queue"]["queue_size"] for e in exporters.values()} == {size}


def test_only_otlp_exporters_are_split(tmp_path):
    kafka = {"name": "k", "type": "kafka"}
    config, exporters = tenant_exporters(tmp_path, "logs", [kafka, EXPORTER])
    assert "auth" not in exporters["kafka/tenant-d-logs-k"]  # Kafka has its own login settings
    assert set(exporters) == {"kafka/tenant-d-logs-k", *(f"otlp_http/tenant-d-logs-x.{d}" for d in QUEUES)}
    for digit in QUEUES:
        pipeline = config["service"]["pipelines"][f"logs/tenant-d.{digit}"]
        assert pipeline["exporters"] == ["kafka/tenant-d-logs-k", f"otlp_http/tenant-d-logs-x.{digit}"]


def test_queues_can_stay_shared(tmp_path):
    config, exporters = tenant_exporters(tmp_path, "metrics", [EXPORTER], splitTenantQueues=False, collectors={"daemon": NO_DISK})
    assert set(exporters) == {"otlp_http/tenant-d-metrics-x"}
    assert exporters["otlp_http/tenant-d-metrics-x"]["sending_queue"] == {"num_consumers": 1}
    assert "tenant_queue" not in json.dumps(config)


def test_metrics_are_sent_in_order(tmp_path):
    own = {**EXPORTER, "name": "own", "config": {"sending_queue": {"num_consumers": 4}}}
    platform = {"metrics": [EXPORTER, {"name": "k", "type": "kafka"}]}
    config, exporters = tenant_exporters(tmp_path, "metrics", [EXPORTER, own], platformDestination={"exporters": platform}, collectors={"daemon": NO_DISK})
    assert config["exporters"]["otlp_http/platform-metrics-x"]["sending_queue"] == {"num_consumers": 1}
    assert "sending_queue" not in config["exporters"]["kafka/platform-metrics-k"]
    assert exporters["otlp_http/tenant-d-metrics-x.0"]["sending_queue"] == {"num_consumers": 1}
    assert exporters["otlp_http/tenant-d-metrics-own.0"]["sending_queue"] == {"num_consumers": 4}


def test_daemon_queues_are_in_a_temporary_volume(tmp_path):
    exporters = [EXPORTER, {"name": "k", "type": "kafka"}, {"name": "f", "type": "file"}]
    overlay = {
        "platformDestination": {"exporters": {"metrics": exporters, "logs": exporters}},
        "collectors": {"logs": {"presets": {"temporaryDiskQueue": {"sizeMiB": 5}}}},
    }
    specs = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))
    daemon, logs = specs["t-daemon"], specs["t-logs"]
    disk = {**DISK, "queue_size": 200 * 2**20}
    assert daemon["config"]["exporters"]["otlp_http/platform-logs-x"]["sending_queue"] == disk
    assert daemon["config"]["exporters"]["otlp_http/platform-metrics-x"]["sending_queue"] == {**disk, "num_consumers": 1}
    assert daemon["config"]["exporters"]["kafka/platform-logs-k"]["sending_queue"] == disk
    assert "sending_queue" not in daemon["config"]["exporters"]["file/platform-logs-f"]
    # A temporary volume needs no root, unlike a host directory.
    assert daemon["volumes"] == [{"name": "exporter-queue", "emptyDir": {}}]
    assert daemon["volumeMounts"] == [{"name": "exporter-queue", "mountPath": "/var/lib/otelcol/queue"}]
    assert "runAsUser" not in (daemon.get("securityContext") or {})
    # The host directory wins where both are set.
    assert logs["config"]["exporters"]["otlp_http/platform-logs-x"]["sending_queue"] == DISK
    assert "exporter-queue" not in [v["name"] for v in logs["volumes"]]


def test_daemon_queues_can_stay_in_memory(tmp_path):
    overlay = {"collectors": {"daemon": NO_DISK}}
    daemon = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-daemon"]
    assert "volumes" not in daemon and "volumeMounts" not in daemon
    assert "file_storage" not in json.dumps(daemon["config"])


@pytest.mark.parametrize("preset", [{"diskQueueMiB": 0}, {"storeCheckpoints": False}])
def test_log_queue_can_stay_in_memory(tmp_path, preset):
    overlay = {"collectors": {"logs": {"presets": {"logsCollection": preset}}}}
    config = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-logs"]["config"]
    assert "file_storage/queue" not in config["extensions"]
    assert not [n for n, e in config["exporters"].items() if "sending_queue" in e or "retry_on_failure" in e]


def test_own_target_allocator_ignores_monitors_of_tenants(tmp_path):
    allocator = {"enabled": True, "prometheusCR": {"enabled": True, "serviceMonitorSelector": {}}}
    overlay = {"collectors": {"daemon": {"targetAllocator": allocator}}}
    [scrape_class] = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-daemon"]["targetAllocator"]["prometheusCR"]["scrapeClasses"]
    assert scrape_class["default"] is True
    assert scrape_class["metricRelabelings"] == [K8S_LABELDROP]
    extract, drop = scrape_class["relabelings"]
    for job in ("podMonitor/id001-shop-dev-dc1/a/0", "probe/id001-shop-dev-dc1/a", "scrapeConfig/id001-shop-dev-dc1/a"):
        assert re.fullmatch(drop["regex"], re.fullmatch(extract["regex"], job)[1]) and drop["action"] == "drop"
    assert not re.fullmatch(drop["regex"], "monitoring")


def test_own_scrape_jobs_are_only_checked_with_a_tenant_pattern(tmp_path):
    job = {"job_name": "a", "static_configs": [{"targets": ["a.invalid:1"]}]}
    config = {"receivers": {"prometheus/own": {"config": {"scrape_configs": [job]}}}, "service": {"pipelines": {"metrics": {"receivers": ["prometheus/own"]}}}}
    rendered = collectors(helm_template(values={"collectors": {"daemon": {"config": config}}}, tmp_path=tmp_path))["t-daemon"]["config"]
    assert rendered["receivers"]["prometheus/own"]["config"]["scrape_configs"] == [job]
    assert "metrics/scraped" not in rendered["service"]["pipelines"]


@pytest.mark.parametrize("deny", [True, False])
def test_own_target_allocator_can_deny_file_access(tmp_path, deny):
    """Without `platformMonitors`, the setting is up to the user."""
    allocator = {"enabled": True, "prometheusCR": {"enabled": True, "denyFSAccessThroughSMs": deny}}
    overlay = {"collectors": {"daemon": {"targetAllocator": allocator}}}
    rendered = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-daemon"]["targetAllocator"]
    assert rendered["prometheusCR"]["denyFSAccessThroughSMs"] is deny


def test_platform_monitors_always_deny_file_access(tmp_path):
    allocator = {"prometheusCR": {"denyFSAccessThroughSMs": False}}
    overlay = {**MONITORS, "collectors": {"daemon": {"targetAllocator": allocator}}}
    rendered = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-daemon"]["targetAllocator"]
    assert rendered["prometheusCR"]["denyFSAccessThroughSMs"] is True


def daemon_config(**config):
    return {"collectors": {"daemon": {"config": config}}}


def tenant_labels(labels, **selector):
    return {"tenantNamespaceSelector": {"labels": labels, **selector}}


def pipelines(**signals):
    return daemon_config(service={"pipelines": {name.replace("_", "/"): p for name, p in signals.items()}})


@pytest.mark.parametrize(
    "overlay, message",
    [
        ({"platformExporters": {"logs": [EXPORTER]}}, "move its content to platformDestination.exporters"),
        ({**MONITORS, "platformExporters": {"metrics": [EXPORTER]}, "platformDestination": {"exporters": {"metrics": []}}}, "move its content to platformDestination.exporters"),
        ({"platformDestination": {"processors": {"logs": ["batch"]}}}, "platformDestination.processors.logs: 'batch' is not supported"),
        ({"platformDestination": {"processors": {"logs": ["transform/typo"]}}}, "'transform/typo' is not defined"),
        ({"tenantDestinations": [{"name": "a", "processors": {"metrics": ["filter/x"]}, "exporters": {"logs": [EXPORTER]}}]}, "tenantDestinations[0].processors.metrics has no effect"),
        (pipelines(logs_all={"receivers": ["otlp"], "exporters": ["otlp_http/platform-logs-central"]}), "'logs/all' would export data of all tenants from the receiver 'otlp'"),
        (pipelines(metrics={"exporters": ["debug", "otlp_http/platform-metrics-central"]}), "'metrics' would export data of all tenants"),
        ({"tenantNamespaceSelector": {"pattern": ""}}, "requires tenantNamespaceSelector.pattern"),
        ({"tenantNamespaceSelector": {"pattern": "id("}}, "missing closing"),
        ({"tenantNamespaceSelector": {"pattern": "(?P<namespace>.+)"}}, "'namespace' is reserved"),
        ({"tenantNamespaceSelector": {"pattern": "(?P<tenant>a[0-9]+)-.+|(?P<tenant>b[0-9]+)-.+"}}, "'tenant' is used more than once"),
        ({"tenantNamespaceSelector": {"pattern": "(?P<tenant>[a-z]+)-(?P<env>dev)|(?P<app>[a-z]+)-(?<env>prod)"}}, "'env' is used more than once"),
        ({"tenantNamespaceSelector": {"nearMiss": {"pattern": "id("}}}, "missing closing"),
        ({"tenantNamespaceSelector": {"nearMiss": {"pattern": "id.*|"}}}, "must not match an empty name"),
        ({"tenantNamespaceSelector": {"nearMiss": {"pattern": "id.*", "action": "drop"}}}, "nearMiss.action was removed"),
        ({"tenantNamespaceSelector": {"nearMiss": {"pattern": "id.*"}}, "platformDestination": {"exporters": {"metrics": [], "logs": []}}}, "nearMiss.pattern requires platformDestination.exporters"),
        ({"tenantNamespaceSelector": {"pattern": "", "nearMiss": {"pattern": "id.*"}}}, "nearMiss.pattern requires tenantNamespaceSelector.pattern"),
        ({"collectors": {"daemon": {"presets": {"tenantMetrics": {"trustedReceivers": ["prometheus/nope"]}}}}}, "'prometheus/nope' is not a receiver of the metrics pipeline"),
        ({"tenantHeaders": {"X-Scope-OrgID": "{nope}"}}, "unknown variable {nope}"),
        ({"tenantHeaders": {"X-Scope-OrgID": "{nope|upper}"}}, "unknown variable {nope}"),
        ({"tenantHeaders": {"X-Scope-OrgID": "{tenant}-{env|uper}"}}, "tenantHeaders.X-Scope-OrgID: unknown modifier 'uper' in {env|uper}; available: lower, upper"),
        ({"tenantMetadata": {"topic": "logs-{tenant|}"}}, "tenantMetadata.topic: unknown modifier ''"),
        ({"tenantHeaders": {"X-Scope-OrgID": "static"}}, "must reference at least one variable"),
        ({"tenantMetadata": {"tenant_header_0": "{tenant}"}}, "is reserved"),
        ({"tenantMetadata": {"tenant_queue": "{tenant}"}}, "is reserved"),
        ({"tenantDestinations": [{"name": "a", "match": {"nope": "x"}, "exporters": {"logs": [EXPORTER]}}]}, "unknown variable 'nope'"),
        ({"tenantDestinations": [{"name": "a", "exporters": {"logs": [EXPORTER]}}] * 2}, "duplicate name 'a'"),
        ({"tenantDestinations": [{"name": "a", "exporters": {"logs": []}}]}, "at least one exporter"),
        ({"tenantDestinations": [{"name": "a", "exporters": {"logs": [{**EXPORTER, "config": {"auth": {"authenticator": "x"}}}]}}]}, "config.auth is not supported"),
        ({"platformDestination": {"exporters": {"logs": [EXPORTER, EXPORTER]}}}, "duplicate exporter"),
        ({**MONITORS, "tenantNamespaceSelector": {"pattern": ""}, "platformDestination": {"exporters": {"metrics": [], "logs": []}}, "tenantDestinations": []}, "platformMonitors.enabled requires tenantNamespaceSelector.pattern"),
        (tenant_labels({"tenant": "a/tenant"}), "tenantNamespaceSelector.labels.dc is missing"),
        (tenant_labels({"env": "a/env"}, pattern=""), "labels.tenant is required without tenantNamespaceSelector.pattern"),
        (tenant_labels({"namespace": "a/b"}), "'namespace' is not a possible variable name"),
        (tenant_labels({"env": "a b"}), "'a b' is not a valid label key"),
        ({**tenant_labels({"env": "a/env"}), "kubeVersionOverride": "1.29.0"}, "requires Kubernetes 1.30"),
        ({**MONITORS, "platformDestination": {"exporters": {"metrics": []}}}, "platformMonitors.enabled requires platformDestination.exporters.metrics"),
        ({**MONITORS, "collectors": {"daemon": {"presets": {"platformMetrics": {"enabled": False}}}}}, "exactly one collector"),
        ({**MONITORS, "collectors": {"daemon": {"targetAllocator": {"prometheusCR": {"serviceMonitorSelector": {}}}}}}, "cannot be combined with platformMonitors.enabled"),
        ({"platformMonitors": {"label": "no-value"}}, "platformMonitors/label"),
        ({"platformDestination": {"trustedSenders": ["10.0.0.1"]}}, "platformDestination/trustedSenders/0"),
        ({"collectors": {"daemon": {"targetAllocator": {"prometheusCR": {"denyFSAccessThroughSMs": "yes"}}}}}, "denyFSAccessThroughSMs"),
    ],
)
def test_invalid_values_fail(tmp_path, overlay, message):
    result = helm_template(VALUES, values=overlay, tmp_path=tmp_path)
    assert result.returncode != 0
    assert message in result.stderr


def test_own_pipeline_with_its_own_receiver_is_allowed(tmp_path):
    """E.g. audit logs, which belong to no tenant."""
    own = {"receivers": ["file_log/audit"], "exporters": ["kafka/audit"]}
    overlay = pipelines(logs_audit=own)
    config = collectors(helm_template(VALUES, values=overlay, tmp_path=tmp_path))["t-daemon"]["config"]
    assert own.items() <= config["service"]["pipelines"]["logs/audit"].items()


def test_collector_without_pipelines_renders(tmp_path):
    bare = {"enabled": True, "suffix": "bare", "config": {"receivers": {"otlp": {"protocols": {"http": {}}}}}}
    assert "t-bare" in collectors(helm_template(VALUES, values={"collectors": {"bare": bare}}, tmp_path=tmp_path))


def test_defaults_of_the_previous_version_are_accepted(tmp_path):
    """`helm upgrade --reuse-values` passes them on."""
    old = {"platformExporters": {"metrics": [], "logs": []}, "tenantNamespaceSelector": {"nearMiss": {"action": "warn"}}}
    assert collectors(helm_template(VALUES, values=old, tmp_path=tmp_path)) == collectors(helm_template(VALUES))


CONTROL_PLANE = {"key": "node-role.kubernetes.io/control-plane", "operator": "Exists", "effect": "NoSchedule"}
OTHER = {"key": "dedicated", "operator": "Exists"}


@pytest.mark.parametrize("values, daemon, logs", [
    ({}, [CONTROL_PLANE], [CONTROL_PLANE]),
    ({"collectors": {"logs": {"presets": {"controlPlaneNodes": {"enabled": False}}}}}, [CONTROL_PLANE], None),
    # Own tolerations add to it, at both levels, and are kept when it is off.
    ({"defaultCRConfig": {"tolerations": [OTHER]}}, [OTHER, CONTROL_PLANE], [OTHER, CONTROL_PLANE]),
    ({"collectors": {"daemon": {"tolerations": [OTHER], "presets": {"controlPlaneNodes": {"enabled": False}}}}}, [OTHER], [CONTROL_PLANE]),
    # The way to do it before the preset existed.
    ({"defaultCRConfig": {"tolerations": [CONTROL_PLANE]}}, [CONTROL_PLANE], [CONTROL_PLANE]),
])
def test_node_collectors_tolerate_control_plane_nodes(tmp_path, values, daemon, logs):
    specs = collectors(helm_template(values=values, tmp_path=tmp_path))
    assert (specs["t-daemon"].get("tolerations"), specs["t-logs"].get("tolerations")) == (daemon, logs)


def test_other_collectors_stay_off_control_plane_nodes(tmp_path):
    specs = collectors(helm_template(values={"collectors": {"extra": {"suffix": "extra", "enabled": True, "mode": "deployment", "config": {
        "receivers": {"otlp": {"protocols": {"grpc": {}}}}, "exporters": {"debug": {}},
        "service": {"pipelines": {"logs": {"receivers": ["otlp"], "exporters": ["debug"]}}}}}}}, tmp_path=tmp_path))
    assert "tolerations" not in specs["t-extra"]


@pytest.mark.parametrize("path, removed", [("platform", "tenantDestinations"), ("tenant", "platformDestination")])
def test_a_single_path_needs_no_routing(path, removed, tmp_path):
    """Without the other destinations, one pipeline decides and drops the other data."""
    values = yaml.safe_load(VALUES.read_text())
    del values[removed]
    for spec in collectors(helm_template(values=values, tmp_path=tmp_path)).values():
        config = spec["config"]
        pipelines = config["service"]["pipelines"]
        assert "logs/entry" not in pipelines and "routing/logs" not in config.get("connectors", {})
        processors = pipelines[f"logs/{path}"]["processors"]
        assert processors.index("transform/tenant-logs") < processors.index(f"filter/{path}-logs") < processors.index("queue_batch")


def test_the_tenant_is_decided_once(rendered):
    """Two decisions could disagree, and then tenant data could reach the platform."""
    for spec in rendered.values():
        pipelines = spec["config"]["service"]["pipelines"]
        for signal in ("metrics", "logs"):
            deciding = [n for n, p in pipelines.items() if f"transform/tenant-{signal}" in p["processors"]]
            assert deciding == ([f"{signal}/entry"] if f"{signal}/platform" in pipelines else [])
            for path in ("platform", "tenant"):
                if f"{signal}/{path}" in pipelines:
                    assert pipelines[f"{signal}/{path}"]["receivers"] == [f"routing/{signal}"]


ALL_LABELS = {"tenant": "a/tenant", "env": "a/env", "dc": "a/dc"}


def test_label_guard(tmp_path):
    result = helm_template(VALUES, values=tenant_labels(ALL_LABELS), tmp_path=tmp_path)
    [policy] = documents(result, "ValidatingAdmissionPolicy")
    [binding] = documents(result, "ValidatingAdmissionPolicyBinding")
    assert binding["spec"] == {"policyName": policy["metadata"]["name"], "validationActions": ["Deny"]}
    [rule] = policy["spec"]["matchConstraints"]["resourceRules"]
    assert rule["resources"] == ["namespaces", "namespaces/status", "namespaces/finalize"]
    [validation] = policy["spec"]["validations"]
    assert '["a/dc","a/env","a/tenant"].all(' in validation["expression"]


@pytest.mark.parametrize("version", ["1.29.0", "1.34.0"])
def test_label_guard_can_be_off(tmp_path, version):
    values = {**tenant_labels(ALL_LABELS, protectLabels=False), "kubeVersionOverride": version}
    assert documents(helm_template(VALUES, values=values, tmp_path=tmp_path), "ValidatingAdmissionPolicy") == []


def test_platform_monitors_exclude_labeled_tenants(tmp_path):
    overlay = {**MONITORS, **tenant_labels(ALL_LABELS, pattern="")}
    result = helm_template(VALUES, values=overlay, tmp_path=tmp_path)
    custom_resources = collectors(result)["t-daemon"]["targetAllocator"]["prometheusCR"]
    no_tenant = {"matchExpressions": [{"key": "a/tenant", "operator": "DoesNotExist"}]}
    for kind in ("podMonitor", "probe", "scrapeConfig", "serviceMonitor"):
        assert custom_resources[f"{kind}NamespaceSelector"] == no_tenant
    [policy] = [p for p in documents(result, "ValidatingAdmissionPolicy") if p["metadata"]["name"].endswith("platform-monitors")]
    expression = policy["spec"]["validations"][0]["expression"]
    assert expression.startswith('!("a/tenant" in namespaceObject.metadata')


def test_install_message_names_the_tenant_label(tmp_path):
    notes = helm_notes(tmp_path, VALUES, values=tenant_labels(ALL_LABELS, pattern=""))
    assert "Tenant namespaces (label a/tenant), first match wins:" in notes
