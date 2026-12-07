"""CLI tests for ./launch.sh flag handling (agent repo).

Feature: on-demand-launch. Validates: Requirements 3.3, 3.5, 9.1 (no apply without
confirmation), 11.2 (same CLI behavior as the EKS repo).

launch.sh runs as a subprocess with stub aws, terraform and git first on PATH.
Each stub appends "<tool> <args>" to $NP_CALLS. NP_LOG_FILE, NP_TF_ENV_DIR and
NP_BOOTSTRAP_DIR point into a temp dir, so the repository's real terraform
directories are never touched and no real apply can run.

No dollar amounts are hardcoded: "within the limit" uses a tiny --hours value and
"over the limit" an extreme one, so the tests survive price table changes.
"""
import os
import subprocess

import pytest

from conftest import repo_root

ACCOUNT = "123456789012"
SMALL_HOURS = "0.001"
HUGE_HOURS = "100000"

STUBS = {
    "aws": r"""#!/usr/bin/env bash
echo "aws $*" >>"$NP_CALLS"
case "$1 $2" in
  "sts get-caller-identity")
    if [ "${STUB_STS_FAIL:-0}" = 1 ]; then
      echo "ExpiredToken: The security token included in the request is expired" >&2
      exit 255
    fi
    printf '%s\t%s\n' "$STUB_ACCOUNT" "arn:aws:iam::$STUB_ACCOUNT:user/test" ;;
  "s3api head-bucket") echo "An error occurred (404) when calling the HeadBucket operation: Not Found" >&2; exit 254 ;;
  "ecr describe-repositories")
    case "$*" in
      *--repository-names*) echo "RepositoryNotFoundException: not found" >&2; exit 254 ;;
    esac ;;
  "resourcegroupstaggingapi get-resources")
    case "$*" in
      *eks:cluster*) echo "${STUB_SIBLING_COUNT:-0}" ;;
    esac ;;
  "service-quotas get-service-quota") echo "1000" ;;
  "freetier get-account-plan-state") echo "PAID" ;;
  "bedrock get-foundation-model"|"bedrock get-inference-profile") echo "ACTIVE" ;;
  "securityhub describe-hub") echo "arn:aws:securityhub:eu-west-1:123456789012:hub/default" ;;
  "guardduty list-detectors"|"accessanalyzer list-analyzers") echo "1" ;;
esac
exit 0
""",
    "git": r"""#!/usr/bin/env bash
echo "git $*" >>"$NP_CALLS"
case "$*" in
  *"remote get-url origin"*) echo "https://github.com/acme/northpay.git"; exit 0 ;;
esac
exit 1
""",
    "terraform": r"""#!/usr/bin/env bash
echo "terraform $*" >>"$NP_CALLS"
exit 0
""",
}


@pytest.fixture
def sandbox(tmp_path):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    for name, body in STUBS.items():
        f = bindir / name
        f.write_text(body)
        f.chmod(0o755)
    envdir = tmp_path / "env"
    envdir.mkdir()
    (envdir / "backend.hcl").write_text('bucket = "x"\n')
    (tmp_path / "bootstrap").mkdir()
    return tmp_path


def run_launch(box, *args, stdin="", env=None, drop=()):
    e = dict(os.environ)
    for k in ("AWS_REGION", "NP_ASSUME_YES", "BUDGET_EMAIL", "NOTIFICATION_EMAIL"):
        e.pop(k, None)
    e.update(
        PATH=f"{box / 'bin'}:{e['PATH']}",
        NP_CALLS=str(box / "calls.txt"),
        NP_LOG_FILE=str(box / "launch.log"),
        NP_TF_ENV_DIR=str(box / "env"),
        NP_BOOTSTRAP_DIR=str(box / "bootstrap"),
        NP_INTERACTIVE="1",
        AWS_REGION="eu-west-1",
        STUB_ACCOUNT=ACCOUNT,
        BUDGET_EMAIL="ops@example.com",
    )
    if env:
        e.update(env)
    for k in drop:
        e.pop(k, None)
    r = subprocess.run(
        [str(repo_root() / "launch.sh"), *args],
        env=e,
        input=stdin,
        capture_output=True,
        text=True,
        timeout=60,
        cwd=str(box),
    )
    calls = (box / "calls.txt").read_text().splitlines() if (box / "calls.txt").exists() else []
    r.calls = calls
    return r


def tf_calls(calls, verb):
    return [c for c in calls if c.startswith("terraform ") and verb in c.split()]


def applies(calls):
    return tf_calls(calls, "apply")


def test_plan_only_makes_no_apply_call_and_exits_zero(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", "--hours", SMALL_HOURS)
    assert r.returncode == 0, (r.stdout, r.stderr)
    assert applies(r.calls) == []
    assert tf_calls(r.calls, "plan"), r.calls
    assert "Plan only: nothing was applied" in r.stdout


def test_non_interactive_without_yes_refuses_and_does_not_apply(sandbox):
    r = run_launch(sandbox, "up", "--hours", SMALL_HOURS, env={"NP_INTERACTIVE": "0"})
    assert r.returncode != 0
    assert "not interactive" in r.stderr
    assert applies(r.calls) == []


def test_yes_flag_confirms_non_interactively(sandbox):
    r = run_launch(sandbox, "up", "--hours", SMALL_HOURS, "--yes", env={"NP_INTERACTIVE": "0"})
    assert r.returncode == 0, (r.stdout, r.stderr)
    assert len(applies(r.calls)) == 1


def test_over_limit_without_override_refuses_with_no_apply(sandbox):
    r = run_launch(sandbox, "up", "--hours", HUGE_HOURS, "--yes")
    assert r.returncode != 0
    assert "exceeds the limit" in r.stdout
    assert "--override-cost-limit" in r.stdout
    assert applies(r.calls) == []


def test_override_still_needs_confirmation_decline_means_no_apply(sandbox):
    r = run_launch(sandbox, "up", "--hours", HUGE_HOURS, "--override-cost-limit", stdin="no\n")
    assert r.returncode != 0
    assert "Override the session cost limit" in r.stdout
    assert "Override not confirmed" in r.stdout
    assert applies(r.calls) == []


def test_override_non_interactive_without_yes_refuses(sandbox):
    r = run_launch(sandbox, "up", "--hours", HUGE_HOURS, "--override-cost-limit",
                   env={"NP_INTERACTIVE": "0"})
    assert r.returncode != 0
    assert applies(r.calls) == []


def test_override_confirmed_proceeds_to_apply(sandbox):
    r = run_launch(sandbox, "up", "--hours", HUGE_HOURS, "--override-cost-limit",
                   stdin="yes\nyes\n")
    assert r.returncode == 0, (r.stdout, r.stderr)
    assert len(applies(r.calls)) == 1


def test_missing_aws_region_exits_nonzero(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", drop=("AWS_REGION",))
    assert r.returncode != 0
    assert "AWS_REGION" in r.stderr
    assert applies(r.calls) == []
    assert tf_calls(r.calls, "plan") == []


def test_expired_credentials_message_names_aws_login(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", env={"STUB_STS_FAIL": "1"})
    assert r.returncode != 0
    assert "aws login" in r.stderr
    assert applies(r.calls) == []


def test_bootstrap_states_no_hourly_charge_and_lists_resources(sandbox):
    r = run_launch(sandbox, "bootstrap", stdin="no\n")
    assert r.returncode != 0
    out = r.stdout
    assert "no hourly charge" in out
    assert "Bootstrap will create" in out
    for item in ("S3 state bucket", "OIDC provider", "CI IAM role", "AWS Budget"):
        assert item in out, item
    assert "Apply the Bootstrap_Stack?" in out
    assert "Bootstrap not confirmed" in out
    assert applies(r.calls) == []


def test_bootstrap_confirmed_applies_only_in_temp_bootstrap_dir(sandbox):
    r = run_launch(sandbox, "bootstrap", stdin="yes\n")
    assert r.returncode == 0, (r.stdout, r.stderr)
    ap = applies(r.calls)
    assert len(ap) == 1
    assert str(sandbox / "bootstrap") in ap[0]
    assert str(repo_root()) not in " ".join(c for c in r.calls if c.startswith("terraform "))


def test_bootstrap_without_budget_email_fails(sandbox):
    r = run_launch(sandbox, "bootstrap", stdin="yes\n", drop=("BUDGET_EMAIL",))
    assert r.returncode != 0
    assert "BUDGET_EMAIL" in r.stderr
    assert applies(r.calls) == []


def test_up_without_any_email_fails(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", "--hours", SMALL_HOURS,
                   drop=("BUDGET_EMAIL", "NOTIFICATION_EMAIL"))
    assert r.returncode != 0
    assert "NOTIFICATION_EMAIL" in r.stderr
    assert tf_calls(r.calls, "plan") == []
    assert applies(r.calls) == []


def test_up_passes_budget_email_as_notification_email(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", "--hours", SMALL_HOURS)
    assert r.returncode == 0, (r.stdout, r.stderr)
    plan = tf_calls(r.calls, "plan")[0]
    assert "notification_email=ops@example.com" in plan


def test_notification_email_takes_precedence_over_budget_email(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", "--hours", SMALL_HOURS,
                   env={"NOTIFICATION_EMAIL": "approvals@example.com"})
    assert r.returncode == 0, (r.stdout, r.stderr)
    plan = tf_calls(r.calls, "plan")[0]
    assert "notification_email=approvals@example.com" in plan
    assert "ops@example.com" not in plan


def test_notification_email_alone_is_enough(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", "--hours", SMALL_HOURS,
                   env={"NOTIFICATION_EMAIL": "approvals@example.com"}, drop=("BUDGET_EMAIL",))
    assert r.returncode == 0, (r.stdout, r.stderr)
    assert "notification_email=approvals@example.com" in tf_calls(r.calls, "plan")[0]


def test_sibling_session_active_shows_combined_cost(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", "--hours", SMALL_HOURS,
                   env={"STUB_SIBLING_COUNT": "1"})
    assert r.returncode == 0, (r.stdout, r.stderr)
    assert "already active" in r.stdout
    assert "Combined:" in r.stdout
    assert "Agent session:" in r.stdout


def test_no_sibling_session_shows_no_combined_cost(sandbox):
    r = run_launch(sandbox, "up", "--plan-only", "--hours", SMALL_HOURS)
    assert "Combined:" not in r.stdout
