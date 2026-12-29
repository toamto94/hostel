import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parent.parent
CHART = ROOT / "charts" / "hostel"
VALUES = ROOT / "tests" / "values" / "multi-tenant.yaml"


def helm_template(*value_files, values=None, tmp_path=None, chart=CHART, show_only=None):
    """Runs `helm template`; `values` is an optional dict layered on top."""
    command = ["helm", "template", "t", str(chart), "--namespace", "obs", "--kube-version", "1.34.0"]
    if show_only:
        command += ["--show-only", show_only]
    for path in value_files:
        command += ["-f", str(path)]
    if values is not None:
        overlay = tmp_path / "overlay.yaml"
        overlay.write_text(yaml.safe_dump(values))
        command += ["-f", str(overlay)]
    return subprocess.run(command, capture_output=True, text=True)


def collectors(result):
    """Returns the rendered OpenTelemetryCollector specs by name."""
    assert result.returncode == 0, result.stderr
    documents = yaml.load_all(result.stdout, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
    return {
        d["metadata"]["name"]: d["spec"]
        for d in documents
        if d and d["kind"] == "OpenTelemetryCollector"
    }


@pytest.fixture(scope="session")
def rendered():
    return collectors(helm_template(VALUES))


@pytest.fixture(scope="session")
def otelcol():
    """The contrib Collector binary, which must match the chart's image version."""
    binary = os.environ.get("OTELCOL") or shutil.which("otelcol-contrib")
    if not binary:
        if os.environ.get("CI"):
            pytest.fail("OTELCOL is not set")
        pytest.skip("set OTELCOL to an otelcol-contrib binary")
    tag = yaml.safe_load((CHART / "values.yaml").read_text())["defaultCRConfig"]["image"]["tag"]
    version = subprocess.run([binary, "--version"], capture_output=True, text=True, check=True).stdout
    assert re.search(rf"\b{re.escape(str(tag))}\b", version), f"chart uses {tag}, binary is {version}"
    return binary


def helm_notes(tmp_path, *value_files, values=None):
    """Returns the text shown after `helm install`. `helm template` leaves NOTES.txt out, so
    this renders a copy of the chart that has the text in a ConfigMap."""
    chart = tmp_path / "chart"
    shutil.copytree(CHART, chart)
    notes = chart / "templates" / "NOTES.txt"
    (chart / "templates" / "_notes.tpl").write_text('{{- define "notes" -}}\n' + notes.read_text() + "{{- end }}")
    notes.unlink()
    (chart / "templates" / "notes.yaml").write_text(
        'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: notes}\ndata: {text: {{ include "notes" . | toJson }}}\n'
    )
    result = helm_template(*value_files, values=values, tmp_path=tmp_path, chart=chart, show_only="templates/notes.yaml")
    assert result.returncode == 0, result.stderr
    return yaml.safe_load(result.stdout)["data"]["text"]


def readme_examples():
    """The complete values in the docs: the quick start, then own processors."""
    text = "".join(p.read_text() for p in (CHART / "README.md.gotmpl", ROOT / "docs" / "customize.md"))
    return [yaml.safe_load(b) for b in re.findall(r"```yaml\n(.*?)```", text, re.S) if "tenantDestinations" in b]
