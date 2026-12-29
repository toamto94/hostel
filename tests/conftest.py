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


def helm_template(*value_files, values=None, tmp_path=None):
    """Runs `helm template`; `values` is an optional dict layered on top."""
    command = ["helm", "template", "t", str(CHART), "--namespace", "obs", "--kube-version", "1.34.0"]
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


def readme_examples():
    """The complete values in the chart README: the quick start, then own processors."""
    readme = (CHART / "README.md.gotmpl").read_text()
    return [yaml.safe_load(b) for b in re.findall(r"```yaml\n(.*?)```", readme, re.S) if "tenantDestinations" in b]
