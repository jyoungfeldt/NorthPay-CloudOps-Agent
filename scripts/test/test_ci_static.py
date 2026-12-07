"""Static checks on the agent GitHub workflows.

Feature: on-demand-launch. Validates: Requirements 9.1

The agent CI never builds or pushes images, so there is no SHA-tag assertion
to make. The checks assert that no workflow applies Terraform and that no
workflow pushes a Docker image (which would need the type=sha tagging rule from
the EKS repo). If a push is ever added, this test fails and forces the author to
add the SHA-tag check.
"""
import os
import re
from pathlib import Path

REPO_ROOT = Path(os.environ.get("REPO_ROOT", Path(__file__).resolve().parents[2]))
WORKFLOWS = REPO_ROOT / ".github" / "workflows"


def _strip_comments(text):
    out = []
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        out.append(re.sub(r"\s+#.*$", "", line))
    return "\n".join(out)


def _workflow_files():
    files = sorted(list(WORKFLOWS.glob("*.yml")) + list(WORKFLOWS.glob("*.yaml")))
    assert files, f"no workflow files found in {WORKFLOWS}"
    return files


def test_no_workflow_runs_terraform_apply():
    for wf in _workflow_files():
        text = _strip_comments(wf.read_text())
        assert not re.search(r"terraform\s+apply", text, re.I), f"{wf.name} contains 'terraform apply'"


def test_no_workflow_runs_terraform_destroy():
    for wf in _workflow_files():
        text = _strip_comments(wf.read_text())
        assert not re.search(r"terraform\s+destroy", text, re.I), f"{wf.name} contains 'terraform destroy'"


def test_no_workflow_pushes_images():
    for wf in _workflow_files():
        text = _strip_comments(wf.read_text())
        assert not re.search(r"docker\s+push", text, re.I), f"{wf.name} runs docker push"
        assert not re.search(r"docker/build-push-action", text), f"{wf.name} uses build-push-action"
        assert not re.search(r"push:\s*true", text), f"{wf.name} sets push: true"
        assert not re.search(r"amazon-ecr-login", text), f"{wf.name} logs in to ECR"
