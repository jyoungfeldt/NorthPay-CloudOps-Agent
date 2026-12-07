"""Parity of launch.sh / teardown.sh between the agent and EKS repos.

Feature: on-demand-launch. Validates: Requirements 11.2

Both repos must expose the same subcommands and flags. Skipped when the sibling
repo is not checked out at ../northpay-eks-platform.
"""
import re
from pathlib import Path

import pytest

from conftest import repo_root

AGENT = repo_root()
EKS = AGENT.parent / "northpay-eks-platform"

pytestmark = pytest.mark.skipif(not (EKS / "launch.sh").exists(), reason="sibling EKS repo not present")


def _flags(script):
    """Flags handled by the argument parser: case labels such as `--hours)` or `--hours=*)`."""
    text = script.read_text()
    found = set()
    for m in re.finditer(r"^\s*((?:-{1,2}[A-Za-z][\w-]*(?:=\*)?\|?)+)\)", text, re.M):
        for alt in m.group(1).split("|"):
            alt = alt.replace("=*", "")
            if alt.startswith("--"):
                found.add(alt)
    return found


def _subcommands(script):
    text = script.read_text()
    m = re.search(r"case \"\$SUBCOMMAND\" in(.*?)esac", text, re.S)
    assert m, "dispatch case not found"
    return set(re.findall(r"^\s*([a-z]+)\)", m.group(1), re.M))


def _usage_subcommands(script):
    return set(re.findall(r"^\s*launch\.sh\s+([a-z]+)\b", script.read_text(), re.M))


def test_launch_subcommands_match():
    assert _subcommands(AGENT / "launch.sh") == _subcommands(EKS / "launch.sh")
    assert _subcommands(AGENT / "launch.sh") == {"preflight", "bootstrap", "up", "status"}


def test_launch_usage_lists_same_subcommands():
    assert _usage_subcommands(AGENT / "launch.sh") == _usage_subcommands(EKS / "launch.sh")


def test_launch_flags_match():
    a, e = _flags(AGENT / "launch.sh"), _flags(EKS / "launch.sh")
    assert a == e, f"only agent: {sorted(a - e)}; only EKS: {sorted(e - a)}"
    assert {"--region", "--hours", "--plan-only", "--override-cost-limit", "--yes"} <= a


def test_teardown_flags_match():
    a, e = _flags(AGENT / "teardown.sh"), _flags(EKS / "teardown.sh")
    assert a == e, f"only agent: {sorted(a - e)}; only EKS: {sorted(e - a)}"
    assert {"--dry-run", "--all", "--region", "--yes"} <= a


def test_shared_library_exposes_same_public_functions():
    def funcs(p):
        return set(re.findall(r"^\s*(np_[a-z_]+)\(\)", p.read_text(), re.M))

    a, e = funcs(AGENT / "scripts/lib/common.sh"), funcs(EKS / "scripts/lib/common.sh")
    # Cluster-specific teardown helpers and the agent-only sibling detection may differ.
    common = {
        "np_aws_call", "np_resolve_account_and_region", "np_log", "np_account_guard", "np_confirm",
        "np_valid_email", "np_price_table_lookup", "np_estimate_cost", "np_cost_gate", "np_check",
        "np_run_preflight", "np_write_tfvars", "np_require_terraform_backend",
        "np_detect_bootstrap_state", "np_session_age_warning", "np_teardown_select_resources",
        "np_teardown_run", "np_leftover_report",
    }
    assert common <= a, sorted(common - a)
    assert common <= e, sorted(common - e)


def test_cost_config_matches():
    def conf(p):
        return dict(re.findall(r"^([A-Z_]+)=(\S+)", p.read_text(), re.M))

    assert conf(AGENT / "scripts/budget.conf") == conf(EKS / "scripts/budget.conf")
