"""CLI tests for ./teardown.sh (agent repo).

Feature: on-demand-launch. Validates: Requirements 5.4, 11.2

teardown.sh runs as a subprocess with stub aws, terraform and git first on PATH.
Each stub appends "<tool> <args>" to $NP_CALLS. NP_LOG_FILE, NP_TF_ENV_DIR and
NP_BOOTSTRAP_DIR point into a temp dir, so the repository is never touched and no
real destroy can run.
"""
import os
import subprocess

import pytest

from conftest import repo_root

ACCOUNT = "123456789012"
BUCKET = f"northpay-agent-tfstate-{ACCOUNT}"

STUBS = {
    "aws": r"""#!/usr/bin/env bash
echo "aws $*" >>"$NP_CALLS"
case "$1 $2" in
  "sts get-caller-identity") printf '%s\t%s\n' "$STUB_ACCOUNT" "arn:aws:iam::$STUB_ACCOUNT:user/test" ;;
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
case "$*" in
  *"state list"*)
    case "$*" in
      *bootstrap*) printf '%s\n' "$STUB_BOOT_STATE" ;;
      *) printf '%s\n' "$STUB_ENV_STATE" ;;
    esac
    ;;
  *" destroy "*)
    case "$*" in
      *bootstrap*) exit 0 ;;
      *) if [ "${STUB_ENV_DESTROY_FAIL:-0}" = 1 ]; then
           echo "Error: simulated destroy failure"; exit 1
         fi ;;
    esac
    ;;
esac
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
    bootdir = tmp_path / "bootstrap"
    bootdir.mkdir()
    (bootdir / "terraform.tfstate").write_text("{}\n")
    return tmp_path


def run_teardown(box, *args, stdin="", env=None, drop=()):
    e = dict(os.environ)
    for k in ("AWS_REGION", "NP_ASSUME_YES", "NOTIFICATION_EMAIL", "BUDGET_EMAIL", "NP_ENV_TF_ARGS",
              "NP_BOOTSTRAP_TF_ARGS"):
        e.pop(k, None)
    e.update(
        PATH=f"{box / 'bin'}:{e['PATH']}",
        NP_CALLS=str(box / "calls.txt"),
        NP_LOG_FILE=str(box / "launch.log"),
        NP_TF_ENV_DIR=str(box / "env"),
        NP_BOOTSTRAP_DIR=str(box / "bootstrap"),
        NP_TEARDOWN_TIMEOUT_SECONDS="0",
        NP_TEARDOWN_POLL_SECONDS="0",
        NP_INTERACTIVE="1",
        AWS_REGION="eu-west-1",
        STUB_ACCOUNT=ACCOUNT,
        STUB_ENV_STATE="aws_lambda_function.tools",
        STUB_BOOT_STATE="aws_s3_bucket.state",
        BUDGET_EMAIL="ops@example.com",
    )
    if env:
        e.update(env)
    for k in drop:
        e.pop(k, None)
    r = subprocess.run(
        [str(repo_root() / "teardown.sh"), *args],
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


def mutating(calls):
    out = []
    for c in calls:
        w = c.split()
        tool, rest = w[0], w[1:]
        if tool == "terraform" and any(x in ("apply", "destroy") for x in rest):
            out.append(c)
        elif tool == "aws" and len(rest) > 1 and rest[1].startswith(
            ("delete-", "terminate-", "release-", "remove-", "put-", "create-", "stop-", "rm")
        ):
            out.append(c)
        elif tool == "aws" and rest[:2] == ["s3", "rm"]:
            out.append(c)
    return out


def bootstrap_mutations(calls):
    return [c for c in mutating(calls) if c.startswith("terraform") and "bootstrap" in c]


def test_dry_run_makes_no_mutating_calls_and_asks_nothing(sandbox):
    r = run_teardown(sandbox, "--dry-run", "--all", stdin="")
    assert r.returncode == 0, (r.stdout, r.stderr)
    assert mutating(r.calls) == []
    assert 'Type "yes"' not in r.stdout
    assert "no confirmation is needed" in r.stdout
    assert "[dry-run] would terraform destroy" in r.stdout


def test_all_second_confirmation_names_agent_state_bucket(sandbox):
    r = run_teardown(sandbox, "--all", stdin="yes\nyes\n")
    assert r.returncode == 0, (r.stdout, r.stderr)
    second = r.stdout.split("--all will PERMANENTLY delete", 1)[1]
    assert f"State bucket:      {BUCKET}" in second
    assert "ECR repositories:" in second
    assert f"Delete the state bucket {BUCKET} and ECR repositories" in second
    assert len(bootstrap_mutations(r.calls)) == 2  # apply force_destroy_state, then destroy


def test_declining_second_confirmation_leaves_bootstrap_untouched(sandbox):
    r = run_teardown(sandbox, "--all", stdin="yes\nno\n")
    assert bootstrap_mutations(r.calls) == []
    assert "Declined" in r.stdout
    assert any(c.startswith("terraform") and "destroy" in c and "bootstrap" not in c
               for c in mutating(r.calls))


def test_destroy_failure_prints_leftover_report_and_exits_nonzero(sandbox):
    r = run_teardown(sandbox, "--yes", env={"STUB_ENV_DESTROY_FAIL": "1"})
    assert r.returncode != 0
    assert "terraform destroy failed" in r.stderr
    assert "Leftover report" in r.stdout


def test_non_interactive_without_yes_is_refused(sandbox):
    r = run_teardown(sandbox, env={"NP_INTERACTIVE": "0"})
    assert r.returncode != 0
    assert "not interactive" in r.stderr
    assert mutating(r.calls) == []


def test_missing_region_exits_nonzero(sandbox):
    r = run_teardown(sandbox, "--yes", drop=("AWS_REGION",))
    assert r.returncode != 0
    assert "Region is not set" in r.stderr
    assert mutating(r.calls) == []


def test_notification_email_passed_to_environment_destroy(sandbox):
    r = run_teardown(sandbox, "--yes", env={"NOTIFICATION_EMAIL": "approvals@example.com"})
    assert r.returncode == 0, (r.stdout, r.stderr)
    destroy = [c for c in r.calls if c.startswith("terraform") and " destroy " in c and "bootstrap" not in c]
    assert destroy, r.calls
    assert "notification_email=approvals@example.com" in destroy[0]
    assert "aws_region=eu-west-1" in destroy[0]


def test_notification_email_falls_back_to_budget_email_then_placeholder(sandbox):
    r = run_teardown(sandbox, "--yes")
    destroy = [c for c in r.calls if c.startswith("terraform") and " destroy " in c and "bootstrap" not in c]
    assert "notification_email=ops@example.com" in destroy[0]
    box2 = sandbox / "second"
    box2.mkdir()
    for name in ("bin", "env", "bootstrap"):
        os.symlink(sandbox / name, box2 / name)
    r2 = run_teardown(box2, "--yes", drop=("BUDGET_EMAIL",))
    destroy2 = [c for c in r2.calls if c.startswith("terraform") and " destroy " in c and "bootstrap" not in c]
    assert "notification_email=teardown@example.com" in destroy2[0]


def test_all_twice_second_run_skips_bootstrap(sandbox):
    r = run_teardown(sandbox, "--all", "--yes", env={"STUB_BOOT_STATE": ""})
    assert "already destroyed" in r.stdout
    assert bootstrap_mutations(r.calls) == []
