"""Property tests for backend rendering, preflight classification,
bootstrap detection, and session age warnings in scripts/lib/common.sh.

np_write_tfvars is intentionally not covered here.
"""
import re
import tempfile
from pathlib import Path

from hypothesis import HealthCheck, given, settings, strategies as st

from conftest import run_bash

PBT = settings(
    max_examples=100,
    deadline=None,
    suppress_health_check=[HealthCheck.too_slow],
)

accounts = st.text(alphabet="0123456789", min_size=1, max_size=12)
regions = st.from_regex(r"[a-z0-9]+(-[a-z0-9]+){0,3}", fullmatch=True)


# Feature: on-demand-launch, Property 4: Terraform backend rendering round-trips and is deterministic
@PBT
@given(account=accounts, region=regions)
def test_property_4_backend_rendering(account, region):
    with tempfile.TemporaryDirectory(prefix="np-be-") as d:
        env = {"NP_TF_ENV_DIR": d}
        r1 = run_bash(f'np_require_terraform_backend "{account}" "{region}"', env=env, tmp_path=d)
        assert r1.returncode == 0, r1.stderr
        first = (Path(d) / "backend.hcl").read_bytes()
        r2 = run_bash(f'np_require_terraform_backend "{account}" "{region}"', env=env, tmp_path=d)
        assert r2.returncode == 0, r2.stderr
        second = (Path(d) / "backend.hcl").read_bytes()
        assert first == second

        text = first.decode()
        bucket = re.search(r'^bucket\s*=\s*"([^"]*)"', text, re.M).group(1)
        reg = re.search(r'^region\s*=\s*"([^"]*)"', text, re.M).group(1)
        assert bucket == f"northpay-agent-tfstate-{account}"
        assert bucket.endswith(account)
        assert reg == region
        # No leftover temp files.
        assert [p.name for p in Path(d).iterdir() if p.name.startswith(".backend")] == []


# (name, required): the agent np_run_preflight check list and required/optional split.
CHECKS = [
    ("identity", True),
    ("account_plan", True),
    ("s3", True),
    ("iam", True),
    ("lambda", True),
    ("stepfunctions", True),
    ("dynamodb", True),
    ("sns", True),
    ("bedrock", True),
    ("bedrock_embedding", True),
    ("security_hub", True),
    ("guardduty", False),
    ("access_analyzer", False),
    ("s3_vectors", False),
]
exit_codes = st.sampled_from([0, 10, 1, 2, 3, 127])


def expected_status(rc, required):
    if rc == 0:
        return "PASS"
    if rc == 10:
        return "WARN"
    return "FAIL" if required else "WARN"


def preflight_call(rcs):
    defs = "\n".join(
        f'np_chk_{name}() {{ echo "outcome {rc}"; return {rc}; }}'
        for (name, _), rc in zip(CHECKS, rcs)
    )
    return (
        f"{defs}\n"
        "np_run_preflight >/dev/null; rc=$?\n"
        'echo "RC=$rc"\n'
        'echo "S3V=$NP_FLAG_S3_VECTORS"\n'
        'echo "STORE=$NP_VECTOR_STORE"\n'
        'echo "EXTRA=$NP_VECTOR_EXTRA_COMPONENTS"\n'
        'for i in "${!CHECK_NAME[@]}"; do echo "S ${CHECK_NAME[$i]} ${CHECK_STATUS[$i]}"; done\n'
        'echo "COUNTS=$NP_PREFLIGHT_PASSED $NP_PREFLIGHT_WARNED $NP_PREFLIGHT_FAILED"\n'
    )


def parse_preflight(stdout):
    lines = stdout.splitlines()
    kv = dict(l.split("=", 1) for l in lines if "=" in l and not l.startswith("S "))
    statuses = {l.split()[1]: l.split()[2] for l in lines if l.startswith("S ")}
    return kv, statuses


# Feature: on-demand-launch, Property 5: Preflight check classification and flags
# **Validates: Requirements 2.3, 2.4, 2.5, 2.6**
@PBT
@given(rcs=st.lists(exit_codes, min_size=len(CHECKS), max_size=len(CHECKS)))
def test_property_5_preflight_classification(rcs):
    r = run_bash(preflight_call(rcs))
    assert r.returncode == 0, r.stderr
    kv, statuses = parse_preflight(r.stdout)

    exp = {n: expected_status(rc, req) for (n, req), rc in zip(CHECKS, rcs)}
    assert statuses == exp

    any_required_fail = any(s == "FAIL" for s in exp.values())
    assert (kv["RC"] != "0") == any_required_fail
    vec_ok = exp["s3_vectors"] == "PASS"
    assert kv["S3V"] == ("true" if vec_ok else "false")
    assert kv["STORE"] == ("s3_vectors" if vec_ok else "opensearch_serverless")
    assert kv["EXTRA"] == ("" if vec_ok else "opensearch_ocu:2")
    vals = list(exp.values())
    assert kv["COUNTS"] == f'{vals.count("PASS")} {vals.count("WARN")} {vals.count("FAIL")}'


# Feature: on-demand-launch, Property 5: Preflight check classification and flags (agent examples)
# **Validates: Requirements 2.3, 2.4, 2.5, 2.6**
def test_property_5_example_bedrock_required_fail_fails_preflight():
    rcs = [0] * len(CHECKS)
    rcs[[n for n, _ in CHECKS].index("bedrock")] = 1
    r = run_bash(preflight_call(rcs))
    kv, statuses = parse_preflight(r.stdout)
    assert statuses["bedrock"] == "FAIL"
    assert kv["RC"] != "0"
    assert kv["COUNTS"] == f"{len(CHECKS) - 1} 0 1"
    assert kv["STORE"] == "s3_vectors"  # an unrelated failure leaves the vector store alone


def test_property_5_example_s3_vectors_warn_flips_to_opensearch():
    rcs = [0] * len(CHECKS)
    rcs[[n for n, _ in CHECKS].index("s3_vectors")] = 1  # optional + non-zero -> WARN
    r = run_bash(preflight_call(rcs))
    kv, statuses = parse_preflight(r.stdout)
    assert statuses["s3_vectors"] == "WARN"
    assert kv["RC"] == "0"  # optional WARN does not fail preflight
    assert kv["S3V"] == "false"
    assert kv["STORE"] == "opensearch_serverless"
    assert kv["EXTRA"] == "opensearch_ocu:2"


def test_property_5_example_all_pass_keeps_s3_vectors():
    r = run_bash(preflight_call([0] * len(CHECKS)))
    kv, _ = parse_preflight(r.stdout)
    assert kv["RC"] == "0"
    assert (kv["S3V"], kv["STORE"], kv["EXTRA"]) == ("true", "s3_vectors", "")


REPO_POOL = ["northpay/agent", "northpay/web", "northpay/worker", "northpay/agent-2", "agent"]


# Feature: on-demand-launch, Property 11: Bootstrap state detection is idempotent and maps existing resources to false
@PBT
@given(
    oidc=st.booleans(),
    budget=st.booleans(),
    bucket=st.booleans(),
    repos=st.lists(st.sampled_from(REPO_POOL), min_size=1, max_size=5, unique=True),
    repo_exists=st.lists(st.booleans(), min_size=5, max_size=5),
    account=st.text(alphabet="0123456789", min_size=12, max_size=12),
    region=st.sampled_from(["us-east-2", "eu-north-1", "ap-south-1"]),
)
def test_property_11_bootstrap_detection(oidc, budget, bucket, repos, repo_exists, account, region):
    arn = f"arn:aws:iam::{account}:oidc-provider/token.actions.githubusercontent.com"
    other = f"arn:aws:iam::{account}:oidc-provider/example.com"
    stub = [
        ("iam list-open-id-connect-providers", 0, f"{other}\t{arn}" if oidc else other),
    ]
    if budget:
        stub.append(("budgets describe-budgets", 0, "other-budget\tnorthpay-free-plan-credit"))
    else:
        stub.append(("budgets describe-budgets", 254, "An error occurred (NotFoundException)"))
    if bucket:
        stub.append(("s3api head-bucket", 0, ""))
    else:
        stub.append(("s3api head-bucket", 254, "An error occurred (404) Not Found"))
    exists = {}
    for repo, ex in zip(repos, repo_exists):
        exists[repo] = ex
        key = f"ecr describe-repositories --region {region} --repository-names {repo} --query"
        if ex:
            stub.append((key, 0, repo))
        else:
            stub.append((key, 254, "RepositoryNotFoundException"))

    call = (
        "for i in 1 2; do\n"
        "  np_detect_bootstrap_state; echo \"RC=$?\"\n"
        "  echo \"F=$NP_CREATE_OIDC_PROVIDER|$NP_CREATE_BUDGET|$NP_CREATE_STATE_BUCKET|$NP_CREATE_ECR_REPOS\"\n"
        "done\n"
    )
    r = run_bash(
        call,
        env={"NP_ACCOUNT_ID": account, "NP_REGION": region, "NP_ECR_REPOS": " ".join(repos)},
        stub=stub,
    )
    assert r.returncode == 0, r.stderr
    out = r.stdout.splitlines()
    assert out[0] == "RC=0" and out[2] == "RC=0"
    assert out[1] == out[3]  # idempotent
    flags = out[1][2:].split("|")
    assert flags[0] == ("false" if oidc else "true")
    assert flags[1] == ("false" if budget else "true")
    assert flags[2] == ("false" if bucket else "true")
    assert flags[3].split() == [x for x in repos if not exists[x]]


# Feature: on-demand-launch, Property 12: Session age warning fires iff elapsed hours >= threshold
@PBT
@given(
    start=st.integers(min_value=0, max_value=2_000_000_000),
    elapsed=st.integers(min_value=0, max_value=100 * 3600),
    thr_tenths=st.integers(min_value=1, max_value=480),
    at_boundary=st.booleans(),
    jitter=st.integers(min_value=-2, max_value=2),
)
def test_property_12_session_age(start, elapsed, thr_tenths, at_boundary, jitter):
    thr = f"{thr_tenths // 10}.{thr_tenths % 10}"
    if at_boundary:
        elapsed = max(0, thr_tenths * 360 + jitter)  # thr hours in seconds, +/- 2s
    now = start + elapsed
    r = run_bash(f"np_session_age_warning {start} {now} {thr}")
    assert r.returncode == 0, r.stderr
    should_warn = elapsed * 10 >= thr_tenths * 3600
    assert ("WARNING" in r.stdout) == should_warn, (thr, elapsed, r.stdout)
    if should_warn:
        assert "still billing" in r.stdout
