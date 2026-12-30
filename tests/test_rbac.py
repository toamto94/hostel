"""Every service account only gets the permissions its components need."""
import pytest
import yaml

from conftest import VALUES, collectors, helm_template

CLUSTER_UID = ("", "namespaces/kube-system")


def permissions(result):
    """Returns {service account: {(group, resource): verbs}} from all roles of the chart itself."""
    assert result.returncode == 0, result.stderr
    documents = [d for d in yaml.safe_load_all(result.stdout) if d]
    roles = {(d["kind"], d["metadata"]["name"]): d for d in documents if d["kind"] in ("ClusterRole", "Role")}
    accounts = {}
    for binding in documents:
        if binding["kind"] not in ("ClusterRoleBinding", "RoleBinding"):
            continue
        role = roles[binding["roleRef"]["kind"], binding["roleRef"]["name"]]
        for subject in binding["subjects"]:
            granted = accounts.setdefault(subject["name"], {})
            for rule in role["rules"]:
                for group in rule.get("apiGroups", ["url"]):
                    for resource in rule.get("resources", rule.get("nonResourceURLs")):
                        names = [f"{resource}/{n}" for n in rule.get("resourceNames", [])] or [resource]
                        for name in names:
                            scope = "" if role["kind"] == "ClusterRole" else role["metadata"]["namespace"] + ":"
                            granted.setdefault((group, scope + name), set()).update(rule["verbs"])
    return accounts


def daemon(tmp_path, collector=None, **values):
    values["collectors"] = {"daemon": collector or {}}
    return permissions(helm_template(VALUES, values=values, tmp_path=tmp_path))


READ = {"get", "list", "watch"}
LEASE = "obs:leases/k8s.objects.receiver.opentelemetry.io"


def test_default_permissions():
    accounts = permissions(helm_template(VALUES))
    assert accounts["t-logs-collector"] == {("", "pods"): READ, ("", "nodes"): {"get"}, CLUSTER_UID: READ}
    assert accounts["t-daemon-collector"] == {
        ("", "pods"): READ,
        ("", "nodes"): {"get"},
        ("", "nodes/metrics"): {"get"},
        CLUSTER_UID: READ,
        ("events.k8s.io", "events"): {"list", "watch"},
        ("coordination.k8s.io", "obs:leases"): {"create"},
        ("coordination.k8s.io", LEASE): {"get", "update"},
    }
    assert "t-daemon-targetallocator" not in accounts


def test_target_allocator_has_its_own_role(tmp_path):
    accounts = daemon(tmp_path, platformMonitors={"enabled": True})
    allocator = accounts["t-daemon-targetallocator"]
    assert ("monitoring.coreos.com", "servicemonitors") in allocator
    assert ("discovery.k8s.io", "endpointslices") in allocator
    assert not [r for r in allocator if "secrets" in r[1] or r[1].startswith("nodes/")]
    # The collector does not need more than without the allocator.
    assert accounts["t-daemon-collector"] == permissions(helm_template(VALUES))["t-daemon-collector"]


@pytest.mark.parametrize("version,resource", [("1.32.0", "nodes/proxy"), ("1.33.0", "nodes/pods")])
def test_kubelet_metrics(tmp_path, version, resource):
    """`nodes/proxy` also allows running commands in pods, so only where nothing else works."""
    collector = {"presets": {"kubeletMetrics": {"enabled": True}}}
    granted = daemon(tmp_path, collector, kubeVersionOverride=version)["t-daemon-collector"]
    assert {r for g, r in granted if r in ("nodes/proxy", "nodes/pods")} == {resource}
    assert granted["", "nodes/stats"] == {"get"}


def test_attributes_of_other_objects(tmp_path):
    extract = {
        "metadata": ["k8s.pod.name", "k8s.deployment.uid", "k8s.node.uid"],
        "labels": [{"from": "namespace", "key": "team"}, {"from": "cronjob", "key": "team"}],
    }
    granted = daemon(tmp_path, {"config": {"processors": {"k8s_attributes": {"extract": extract}}}})["t-daemon-collector"]
    for resource in [("", "namespaces"), ("", "nodes"), ("apps", "replicasets"), ("batch", "jobs"), ("batch", "cronjobs")]:
        assert granted[resource] == READ
    assert ("apps", "deployments") not in granted


def test_own_objects_and_scrape_jobs(tmp_path):
    token = "/var/run/secrets/kubernetes.io/serviceaccount/token"
    receivers = {
        "k8s_objects/own": {"objects": [{"name": "deployments", "mode": "watch"}, {"name": "issuers", "group": "cert-manager.io"}]},
        "k8s_objects/unused": {"objects": [{"name": "secrets"}]},
        "prometheus/own": {"config": {"scrape_configs": [
            {"job_name": "a", "kubernetes_sd_configs": [{"role": "endpointslice"}], "authorization": {"credentials_file": token}},
        ]}},
    }
    pipelines = {"logs": {"receivers": ["k8s_objects/own"]}, "metrics": {"receivers": ["prometheus/own"]}}
    granted = daemon(tmp_path, {"config": {"receivers": receivers, "service": {"pipelines": pipelines}}})["t-daemon-collector"]
    assert granted["apps", "deployments"] == {"list", "watch"}
    assert granted["cert-manager.io", "issuers"] == {"list"}
    assert granted["", "services"] == granted["discovery.k8s.io", "endpointslices"] == READ
    assert granted["url", "/metrics"] == {"get"}
    assert ("", "secrets") not in granted


def test_extra_rules_and_names(tmp_path):
    rules = [{"apiGroups": ["example.com"], "resources": ["things"], "verbs": ["get"]}]
    collector = {"serviceAccount": "own"}
    result = helm_template(VALUES, values={"clusterRole": {"rules": rules, "name": "x"}, "collectors": {"daemon": collector}}, tmp_path=tmp_path)
    accounts = permissions(result)
    assert accounts["own"]["example.com", "things"] == accounts["t-logs-collector"]["example.com", "things"] == {"get"}
    assert "t-daemon-collector" not in accounts
    assert "name: x-t-daemon-collector" in result.stdout


def test_roles_can_be_switched_off(tmp_path):
    accounts = daemon(tmp_path, clusterRole={"enabled": False})
    assert not [a for a in accounts if a.endswith("-collector")]


def test_kubelet_certificates_can_be_verified(tmp_path):
    def settings(**values):
        config = collectors(helm_template(VALUES, values=values, tmp_path=tmp_path))["t-daemon"]["config"]
        receivers = config["receivers"]
        jobs = [receivers[f"prometheus/{n}"]["config"]["scrape_configs"][0]["tls_config"] for n in ("kubelet", "cadvisor")]
        stats = receivers["kubelet_stats"]
        return jobs + [{k: stats[k] for k in ("ca_file", "insecure_skip_verify")}]

    stats = {"daemon": {"presets": {"kubeletMetrics": {"enabled": True}}}}
    cluster_ca = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
    assert settings(collectors=stats) == [{"ca_file": cluster_ca, "insecure_skip_verify": True}] * 3
    tls = {"presets": {"kubeletTLS": {"insecureSkipVerify": False, "caFile": "/ca/kubelet.crt"}}}
    assert settings(collectors=stats, defaultCRConfig=tls) == [{"ca_file": "/ca/kubelet.crt", "insecure_skip_verify": False}] * 3


def test_tenant_labels_need_the_namespaces(tmp_path):
    labels = {"tenant": "a/tenant", "env": "a/env", "dc": "a/dc"}
    accounts = permissions(helm_template(VALUES, values={"tenantNamespaceSelector": {"labels": labels}}, tmp_path=tmp_path))
    before = permissions(helm_template(VALUES))
    for name in ("t-daemon-collector", "t-logs-collector"):
        added = {k: v for k, v in accounts[name].items() if before[name].get(k) != v}
        assert added == {("", "namespaces"): READ}
