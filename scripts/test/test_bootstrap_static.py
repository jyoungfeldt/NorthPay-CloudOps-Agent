"""Static checks on fixed Bootstrap_Stack attributes (regex over bootstrap/*.tf).

Feature: on-demand-launch. Validates: Requirements 6.3, 6.4, 8.1, 8.2, 8.4

No AWS credentials or terraform plan needed. Comments are stripped before matching.
"""
import os
import re
from pathlib import Path

import pytest

REPO_ROOT = Path(os.environ.get("REPO_ROOT", Path(__file__).resolve().parents[2]))
BOOTSTRAP = REPO_ROOT / "bootstrap"


def _strip_comments(text):
    out = []
    for line in text.splitlines():
        s = line.lstrip()
        if s.startswith("#") or s.startswith("//"):
            continue
        out.append(re.sub(r"\s+#.*$", "", line))
    return "\n".join(out)


def _all_tf():
    files = sorted(BOOTSTRAP.glob("*.tf"))
    assert files, f"no .tf files in {BOOTSTRAP}"
    return "\n".join(_strip_comments(f.read_text()) for f in files)


def _block(text, header_regex):
    """Return the brace-balanced body of the first block whose header matches."""
    m = re.search(header_regex + r"[^{]*\{", text)
    assert m, f"block not found: {header_regex}"
    depth, i = 1, m.end()
    while depth and i < len(text):
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        i += 1
    return text[m.end():i - 1]


def _budget():
    return _block(_all_tf(), r'resource\s+"aws_budgets_budget"\s+"\w+"')


def _variable(name):
    return _block(_all_tf(), rf'variable\s+"{name}"')


def test_budget_is_monthly():
    assert re.search(r'time_unit\s*=\s*"MONTHLY"', _budget())


def test_budget_cost_types_include_credits_refunds_discounts():
    ct = _block(_budget(), r"cost_types")
    for key in ("include_credit", "include_refund", "include_discount"):
        assert re.search(rf"{key}\s*=\s*true", ct), f"{key} must be true"


def test_actual_notifications_driven_by_threshold_variable():
    b = _budget()
    dyn = _block(b, r'dynamic\s+"notification"')
    assert "var.budget_thresholds_percent" in dyn
    assert re.search(r'notification_type\s*=\s*"ACTUAL"', dyn)
    assert re.search(r'threshold_type\s*=\s*"PERCENTAGE"', dyn)
    default = re.search(r"default\s*=\s*\[([^\]]*)\]", _variable("budget_thresholds_percent"))
    assert default, "budget_thresholds_percent has no list default"
    assert [int(x) for x in default.group(1).split(",")] == [50, 80, 100]


def test_exactly_one_forecasted_notification_at_100():
    b = _budget()
    # Static (non-dynamic) notification blocks only.
    dyn = _block(b, r'dynamic\s+"notification"')
    static = b.replace(dyn, "")
    forecasted = [m for m in re.finditer(r'notification_type\s*=\s*"FORECASTED"', static)]
    assert len(forecasted) == 1
    assert "FORECASTED" not in dyn
    note = _block(static, r"(?m)^\s*notification")
    assert re.search(r"threshold\s*=\s*100\b", note)
    assert re.search(r'threshold_type\s*=\s*"PERCENTAGE"', note)


def test_ecr_lifecycle_untagged_7_days_keep_10():
    text = _all_tf()
    pol = _block(text, r'resource\s+"aws_ecr_lifecycle_policy"\s+"\w+"')
    untagged = re.search(
        r'tagStatus\s*=\s*"untagged"\s*,\s*countType\s*=\s*"sinceImagePushed"\s*,'
        r'\s*countUnit\s*=\s*"days"\s*,\s*countNumber\s*=\s*7\b', pol)
    assert untagged, "untagged-after-7-days rule missing"
    keep = re.search(
        r'tagStatus\s*=\s*"any"\s*,\s*countType\s*=\s*"imageCountMoreThan"\s*,'
        r'\s*countNumber\s*=\s*10\b', pol)
    assert keep, "keep-10-images rule missing"
    assert pol.count('type         = "expire"') + pol.count('type = "expire"') >= 2
    # ECR requires the tagStatus=any rule to have the highest priority number.
    assert pol.index("untagged") < pol.index('"any"')


def test_ecr_scan_on_push_and_aes256_encryption():
    repo = _block(_all_tf(), r'resource\s+"aws_ecr_repository"\s+"\w+"')
    assert re.search(r"scan_on_push\s*=\s*true", repo)
    assert re.search(r'encryption_type\s*=\s*"AES256"', repo)


def test_budget_email_has_no_default_and_rejects_empty():
    v = _variable("budget_email")
    assert not re.search(r"^\s*default\s*=", v, re.M), "budget_email must have no default"
    val = _block(v, r"validation")
    cond = re.search(r"condition\s*=\s*(.+)", val).group(1)
    assert "var.budget_email" in cond and "regex" in cond
    pattern = re.search(r'regex\("((?:[^"\\]|\\.)*)"', cond).group(1).replace("\\\\", "\\")
    assert not re.match(pattern, ""), "validation regex must reject empty string"
    assert not re.match(pattern, "no-at-sign.example.com")
    assert re.match(pattern, "you@example.com")


HOURLY_TYPES = [
    "aws_instance", "aws_nat_gateway", "aws_eks_cluster", "aws_eks_node_group",
    "aws_lb", "aws_alb", "aws_elb", "aws_rds_cluster", "aws_rds_cluster_instance",
    "aws_db_instance", "aws_opensearch_domain", "aws_opensearchserverless_collection",
    "aws_elasticache_cluster", "aws_elasticache_replication_group",
    "aws_vpc_endpoint", "aws_eip", "aws_launch_template", "aws_autoscaling_group",
    "aws_ecs_service", "aws_redshift_cluster", "aws_mq_broker", "aws_msk_cluster",
    "aws_grafana_workspace", "aws_prometheus_workspace", "aws_kms_key",
]


@pytest.mark.parametrize("rtype", HOURLY_TYPES)
def test_no_hourly_charge_resource_types(rtype):
    pattern = rf'^\s*(resource|data)\s+"{rtype}"\s'
    assert not re.search(pattern, _all_tf(), re.M), f"bootstrap must not contain {rtype}"
