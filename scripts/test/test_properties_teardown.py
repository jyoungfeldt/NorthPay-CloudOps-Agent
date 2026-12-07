"""Property tests for the agent teardown section of scripts/lib/common.sh
(np_teardown_run, np_teardown_select_resources, np_leftover_report).

The agent teardown cleans up Step Functions executions and the versioned
runbooks S3 bucket before terraform destroy, then reports leftovers (the EKS
categories plus Lambda, Step Functions state machines, DynamoDB tables, S3
buckets, Bedrock knowledge bases and S3 Vectors buckets).

The tests source common.sh and then redefine the stubbable wrappers
(np_aws_call, np_tf_state_list, np_tf_destroy, np_tf_destroy_bootstrap) with a
small file-backed mock backend. The backend keeps its state in files under
$NP_MOCK_DIR and appends every call to $NP_MOCK_DIR/calls.log as
"<seq>|<KIND>|<detail>" where KIND is
  MUT       mutating call (stop, delete, destroy)
  READ      read of account state, with n=<result count>
  LEFTOVER  a Leftover_Report query
  OTHER     anything else
The sequence number comes from a counter file, so it is shared across the
subshells that common.sh uses.
"""
import re
import tempfile
from pathlib import Path

from hypothesis import HealthCheck, event, given, settings, strategies as st

from conftest import run_bash

PBT = settings(
    max_examples=100,
    deadline=None,
    suppress_health_check=[HealthCheck.too_slow],
)

REGION = "eu-west-1"
ACCOUNT = "123456789012"

LO_CATS = [
    "ec2_instance",
    "nat_gateway",
    "elastic_ip",
    "load_balancer",
    "ebs_volume",
    "eks_cluster",
    "rds_cluster",
    "opensearch_collection",
    "log_group",
    "lambda_function",
    "state_machine",
    "dynamodb_table",
    "s3_bucket",
    "bedrock_knowledge_base",
    "s3vectors_bucket",
]
CLUSTER_FILES = ["sfn_exec", "versions", "markers", "nobucket", "tf_state"]
STATE_FILES = CLUSTER_FILES + [f"lo_{c}" for c in LO_CATS]
# Resources that `terraform destroy` removes in the mock.
TF_OWNED = ["lo_state_machine"]

MOCK = r"""
M="$NP_MOCK_DIR"
mseq() { local n; n=$(cat "$M/seq" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >"$M/seq"; echo "$n"; }
mlog() { local n; n=$(mseq); printf '%s|%s|%s\n' "$n" "$1" "$2" >>"$M/calls.log"; }
mcount() { if [ -s "$M/$1" ]; then awk 'NF' "$M/$1" | wc -l | tr -d ' '; else echo 0; fi; }
mread() { [ -f "$M/$1" ] && awk 'NF' "$M/$1"; return 0; }
mstuck() { case " ${NP_MOCK_STUCK:-} " in *" $1 "*) return 0 ;; esac; return 1; }
# Leftover files hold lines "tagged <id>" or "untagged <id>".
mlo() {
  [ -f "$M/lo_$1" ] || return 0
  if [ "$2" = 1 ]; then awk '$1 == "tagged" { print $2 }' "$M/lo_$1"; else awk 'NF { print $2 }' "$M/lo_$1"; fi
}
mlocount() { mlo "$1" 1 | awk 'NF' | wc -l | tr -d ' '; }

np_tf_state_list() { mlog READ "tfstate"; mread tf_state; }

np_tf_destroy() {
  mlog MUT "tf_destroy exec=$(mcount sfn_exec) ver=$(mcount versions) mark=$(mcount markers)"
  if [ "${NP_MOCK_DESTROY_FAIL:-0}" = 1 ]; then echo "Error: simulated destroy failure"; return 1; fi
  : >"$M/tf_state"
  : >"$M/lo_state_machine"
  return 0
}

np_tf_bootstrap_state_list() { mlog READ "bootstrap_state"; mread boot_state; }
np_tf_destroy_bootstrap() { mlog MUT "tf_destroy_bootstrap"; : >"$M/boot_state"; return 0; }

np_aws_call() {
  local svc="${1:-}" op="${2:-}" a proj=0 rtype="" tagproj=0 prev="" cat sm="" arn="" payload="" prefix=""
  for a in "$@"; do
    [ "$a" = "Name=tag:Project,Values=$NP_PROJECT_TAG" ] && proj=1
    [ "$a" = "Key=Project,Values=$NP_PROJECT_TAG" ] && tagproj=1
    [ "$prev" = "--resource-type-filters" ] && rtype="$a"
    [ "$prev" = "--state-machine-arn" ] && sm="$a"
    [ "$prev" = "--execution-arn" ] && arn="$a"
    [ "$prev" = "--delete" ] && payload="$a"
    [ "$prev" = "--prefix" ] && prefix="$a"
    prev="$a"
  done
  case "$svc $op" in
    "stepfunctions list-executions")
      mlog READ "exec n=$(mcount sfn_exec)"
      awk -v sm="$sm" '$1 == sm { print $2 }' "$M/sfn_exec" | tr '\n' '\t'
      return 0
      ;;
    "stepfunctions stop-execution")
      mlog MUT "stop-execution $arn"
      if ! mstuck sfn; then
        grep -v -F -- " $arn" "$M/sfn_exec" >"$M/sfn_exec.tmp" || true
        mv "$M/sfn_exec.tmp" "$M/sfn_exec"
      fi
      return 0
      ;;
    "s3api list-object-versions")
      if [ -s "$M/nobucket" ]; then echo "An error occurred (NoSuchBucket) when calling the ListObjectVersions operation"; return 254; fi
      case "$*" in
        *"Objects: Versions["*)
          mlog READ "bucket n=$(mcount versions)"
          if [ "$(mcount versions)" -gt 0 ]; then echo '{"Objects":[{"Key":"v1","VersionId":"1"}]}'; else echo '{"Objects": null}'; fi ;;
        *)
          mlog READ "bucket n=$(mcount markers)"
          if [ "$(mcount markers)" -gt 0 ]; then echo '{"Objects":[{"Key":"m1","VersionId":"2"}]}'; else echo '{"Objects": null}'; fi ;;
      esac
      return 0
      ;;
    "s3api delete-objects")
      mlog MUT "empty-bucket batch"
      if mstuck bucket; then echo "An error occurred (AccessDenied) simulated"; return 1; fi
      case "$payload" in
        *'"Key":"v'*) : >"$M/versions" ;;
        *'"Key":"m'*) : >"$M/markers" ;;
      esac
      return 0
      ;;
  esac
  case "$op" in
    delete-*|terminate-*|release-*|remove-*|put-*|create-*|modify-*|stop-*|start-*|detach-*|disassociate-*|scale-*)
      mlog MUT "aws $*"; return 0 ;;
  esac
  case "$svc $op" in
    "ec2 describe-instances") mlog LEFTOVER ec2_instance; mlo ec2_instance "$proj" ;;
    "ec2 describe-nat-gateways") mlog LEFTOVER nat_gateway; mlo nat_gateway "$proj" ;;
    "ec2 describe-addresses") mlog LEFTOVER elastic_ip; mlo elastic_ip "$proj" ;;
    "ec2 describe-volumes") mlog LEFTOVER ebs_volume; mlo ebs_volume "$proj" ;;
    "s3vectors list-vector-buckets")
      mlog LEFTOVER s3vectors_bucket
      mlo s3vectors_bucket 0 | awk -v p="$prefix" 'index($0, p) == 1'
      ;;
    "resourcegroupstaggingapi get-resources")
      case "$rtype" in
        elasticloadbalancing:loadbalancer) cat=load_balancer ;;
        eks:cluster) cat=eks_cluster ;;
        rds:cluster) cat=rds_cluster ;;
        aoss:collection) cat=opensearch_collection ;;
        logs:log-group) cat=log_group ;;
        lambda:function) cat=lambda_function ;;
        states:stateMachine) cat=state_machine ;;
        dynamodb:table) cat=dynamodb_table ;;
        s3:bucket) cat=s3_bucket ;;
        bedrock:knowledge-base) cat=bedrock_knowledge_base ;;
        *) cat="" ;;
      esac
      [ -n "$cat" ] || return 0
      if [ "$tagproj" = 1 ]; then
        # State machines are queried by the cleanup step and by the report.
        if [ "$cat" = state_machine ]; then mlog READ "sm n=$(mlocount state_machine)"; else mlog LEFTOVER "$cat"; fi
        mlo "$cat" 1
      else
        mlo "$cat" 0
      fi
      ;;
    *) mlog OTHER "aws $*" ;;
  esac
  return 0
}
"""

BASE_ENV = {
    "NP_TEARDOWN_TIMEOUT_SECONDS": "0",
    "NP_TEARDOWN_POLL_SECONDS": "0",
    "NP_REGION": REGION,
    "NP_ACCOUNT_ID": ACCOUNT,
    "NP_ASSUME_YES": "1",
}


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def seed(mock: Path, state: dict):
    mock.mkdir(parents=True, exist_ok=True)
    for f in STATE_FILES:
        lines = state.get(f, [])
        (mock / f).write_text("".join(f"{x}\n" for x in lines))
    (mock / "env").mkdir(exist_ok=True)
    # Bootstrap_Stack state: non-empty at start, emptied by np_tf_destroy_bootstrap.
    (mock / "boot_state").write_text("aws_s3_bucket.state\n")


def snapshot(mock: Path) -> dict:
    return {f: sorted((mock / f).read_text().split("\n")) for f in STATE_FILES}


def seeded_snapshot(state: dict) -> dict:
    return {f: sorted(list(state.get(f, [])) + [""]) for f in STATE_FILES}


def parse_log(mock: Path):
    p = mock / "calls.log"
    if not p.exists():
        return []
    out = []
    for line in p.read_text().splitlines():
        seq, kind, detail = line.split("|", 2)
        out.append((int(seq), kind, detail))
    return out


def last_seq(mock: Path) -> int:
    p = mock / "seq"
    return int(p.read_text().strip()) if p.exists() else 0


def run_mock(d: Path, call: str, env=None):
    full = dict(BASE_ENV)
    full["NP_MOCK_DIR"] = str(d / "mock")
    full["NP_TF_ENV_DIR"] = str(d / "mock" / "env")
    full["NP_BOOTSTRAP_DIR"] = str(d / "bootstrap")
    if env:
        full.update(env)
    return run_bash(MOCK + "\n" + call, env=full, tmp_path=d)


def muts(log):
    return [(s, d) for s, k, d in log if k == "MUT"]


# ---------------------------------------------------------------------------
# Strategies
# ---------------------------------------------------------------------------
word = st.from_regex(r"[a-z][a-z0-9]{0,5}", fullmatch=True)


def sm_arn(name):
    return f"arn:aws:states:{REGION}:{ACCOUNT}:stateMachine:{name}"


def exec_arn(sm_name, ex):
    return f"arn:aws:states:{REGION}:{ACCOUNT}:execution:{sm_name}:{ex}"


@st.composite
def cluster_states(draw, clean=False):
    """An account state plus mock behaviour switches.

    clean=True forbids orphans, stuck cleanup and destroy failure, so a real
    run always completes with an empty Leftover_Report.
    """
    sms = draw(st.lists(word, unique=True, max_size=2))
    execs = []
    for sm in sms:
        for ex in draw(st.lists(word, unique=True, max_size=2)):
            execs.append(f"{sm_arn(sm)} {exec_arn(sm, ex)}")
    n_ver = draw(st.integers(min_value=0, max_value=3))
    n_mark = draw(st.integers(min_value=0, max_value=2))
    nobucket = (not n_ver and not n_mark) and draw(st.booleans())
    tf_state = draw(st.booleans())
    if clean and sms:
        tf_state = True  # destroy removes the state machines
    elif not clean and sms and not tf_state:
        pass  # orphaned state machines: they stay in the Leftover_Report
    stuck = () if clean else draw(
        st.sampled_from([(), (), (), ("sfn",), ("bucket",), ("sfn", "bucket")])
    )
    destroy_fail = False if clean else draw(st.booleans())
    state = {
        "sfn_exec": execs,
        "versions": [f"v{i}" for i in range(n_ver)],
        "markers": [f"m{i}" for i in range(n_mark)],
        "nobucket": ["1"] if nobucket else [],
        "tf_state": ["aws_lambda_function.tools"] if tf_state else [],
        "lo_state_machine": [f"tagged {sm_arn(n)}" for n in sms],
    }
    return state, stuck, destroy_fail


def stored_id(cat, ident):
    r, a = REGION, ACCOUNT
    return {
        "log_group": f"arn:aws:logs:{r}:{a}:log-group:{ident}:*",
        "lambda_function": f"arn:aws:lambda:{r}:{a}:function:{ident}",
        "dynamodb_table": f"arn:aws:dynamodb:{r}:{a}:table/{ident}",
        "s3_bucket": f"arn:aws:s3:::{ident}",
        "bedrock_knowledge_base": f"arn:aws:bedrock:{r}:{a}:knowledge-base/{ident}",
    }.get(cat, ident)


@st.composite
def leftover_inventories(draw, exclude=()):
    """Per category: list of (tagged, entry). Returns (state files, expected)."""
    files, expected = {}, []
    for ci, cat in enumerate(LO_CATS):
        if cat in exclude:
            continue
        flags = draw(st.lists(st.booleans(), max_size=3))
        lines = []
        for j, tagged in enumerate(flags):
            if cat == "s3vectors_bucket":
                # No tag query: matched by the name prefix.
                ident = f"{'northpay-cloudops' if tagged else 'other'}-{'TAG' if tagged else 'UNT'}-{cat}-{ci}{j}"
            else:
                ident = f"{'TAG' if tagged else 'UNT'}-{cat}-{ci}{j}"
            lines.append(f"{'tagged' if tagged else 'untagged'} {stored_id(cat, ident)}")
            if tagged:
                expected.append((cat, ident))
        files[f"lo_{cat}"] = lines
    return files, expected


def suggestion(cat, ident):
    r = REGION
    return {
        "ec2_instance": f"aws ec2 terminate-instances --region {r} --instance-ids {ident}",
        "nat_gateway": f"aws ec2 delete-nat-gateway --region {r} --nat-gateway-id {ident}",
        "elastic_ip": f"aws ec2 release-address --region {r} --allocation-id {ident}",
        "load_balancer": f"aws elbv2 delete-load-balancer --region {r} --load-balancer-arn {ident}",
        "ebs_volume": f"aws ec2 delete-volume --region {r} --volume-id {ident}",
        "eks_cluster": f"aws eks delete-cluster --region {r} --name {ident}",
        "rds_cluster": f"aws rds delete-db-cluster --region {r} --skip-final-snapshot --db-cluster-identifier {ident}",
        "opensearch_collection": f"aws opensearchserverless delete-collection --region {r} --id {ident}",
        "log_group": f"aws logs delete-log-group --region {r} --log-group-name {ident}",
        "lambda_function": f"aws lambda delete-function --region {r} --function-name {ident}",
        "state_machine": f"aws stepfunctions delete-state-machine --region {r} --state-machine-arn {ident}",
        "dynamodb_table": f"aws dynamodb delete-table --region {r} --table-name {ident}",
        "s3_bucket": f"aws s3api delete-bucket --region {r} --bucket {ident}   (empty all object versions first)",
        "bedrock_knowledge_base": f"aws bedrock-agent delete-knowledge-base --region {r} --knowledge-base-id {ident}",
        "s3vectors_bucket": f"aws s3vectors delete-vector-bucket --region {r} --vector-bucket-name {ident}   (delete its indexes first)",
    }[cat]


def cleanup_completes(state, stuck):
    """Python model of when np_teardown_run's cleanup steps succeed."""
    sfn_ok = not state["sfn_exec"] or "sfn" not in stuck
    objects = bool(state["versions"] or state["markers"])
    bucket_ok = not objects or "bucket" not in stuck
    return sfn_ok and bucket_ok


def real_env(stuck, destroy_fail):
    return {
        "NP_MOCK_STUCK": " ".join(stuck),
        "NP_MOCK_DESTROY_FAIL": "1" if destroy_fail else "0",
    }


# ---------------------------------------------------------------------------
# Property 6
# ---------------------------------------------------------------------------
# Feature: on-demand-launch, Property 6: Teardown never destroys infrastructure before dependent cleanup is observed complete
# **Validates: Requirements 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10, 6.2**
@PBT
@given(cs=cluster_states(), use_all=st.booleans())
def test_property_6_destroy_only_after_cleanup_then_report(cs, use_all):
    state, stuck, destroy_fail = cs
    expect_cleanup = cleanup_completes(state, stuck)
    expect_destroy = expect_cleanup and bool(state["tf_state"])
    event(f"cleanup_completes={expect_cleanup}")
    event(f"destroy_called={expect_destroy}")

    with tempfile.TemporaryDirectory(prefix="np-td6-") as t:
        d = Path(t)
        seed(d / "mock", state)
        flag = "--all" if use_all else ""
        r = run_mock(d, f"np_teardown_run {flag}; exit $?", env=real_env(stuck, destroy_fail))
        log = parse_log(d / "mock")

        destroys = [(s, x) for s, x in muts(log) if x.startswith("tf_destroy ")]
        assert len(destroys) == int(expect_destroy), (r.stdout, r.stderr, log)

        cleanups = [s for s, x in muts(log) if x.startswith("stop-execution ") or x.startswith("empty-bucket")]
        leftovers = [s for s, k, _ in log if k == "LEFTOVER"]
        # The leftover report always runs, whatever happened before it.
        assert leftovers, (r.stdout, r.stderr, log)
        # ... and after every cleanup/destroy mutation (the Bootstrap_Stack step comes later).
        pre = [s for s, x in muts(log) if x != "tf_destroy_bootstrap"]
        assert all(s < min(leftovers) for s in pre)

        if destroys:
            dseq, detail = destroys[0]
            # Cleanup was complete when destroy ran ...
            assert detail == "tf_destroy exec=0 ver=0 mark=0", detail
            # ... after every cleanup mutation ...
            assert all(s < dseq for s in cleanups)
            # ... and it was observed: the last read of each dependent resource
            # before destroy found nothing.
            for key, had in (
                ("exec", bool(state["sfn_exec"])),
                ("bucket", bool(state["versions"] or state["markers"])),
            ):
                reads = [
                    int(re.search(r"n=(\d+)", x).group(1))
                    for s, k, x in log
                    if k == "READ" and x.startswith(key + " ") and s < dseq
                ]
                if had:
                    assert reads, (key, log)
                if reads:
                    assert reads[-1] == 0, (key, reads, log)
            # The report comes after destroy, success or failure.
            assert all(s > dseq for s in leftovers)
            if destroy_fail:
                assert r.returncode != 0
        if not expect_cleanup:
            assert r.returncode != 0

        boots = [s for s, x in muts(log) if x == "tf_destroy_bootstrap"]
        if use_all:
            # The report must also be empty: state machines that terraform did
            # not destroy stay in it and block the Bootstrap_Stack step.
            orphans = bool(state["lo_state_machine"]) and not expect_destroy
            should = expect_cleanup and not (destroy_fail and expect_destroy) and not orphans
            assert len(boots) == int(should), (r.stdout, r.stderr, log)
            if boots:
                assert all(boots[0] > s for s in leftovers)
        else:
            assert boots == []


# ---------------------------------------------------------------------------
# Property 7
# ---------------------------------------------------------------------------
def planned_actions(stdout):
    actions, boot_lines = [], 0
    for line in stdout.splitlines():
        if not line.startswith("[dry-run] "):
            continue
        body = line[len("[dry-run] "):]
        m = re.match(r"would stop Step Functions execution (\S+)$", body)
        if m:
            actions.append(("stop", m.group(1)))
        elif re.match(r"would delete all object versions and delete markers in s3://\S+$", body):
            actions.append(("empty-bucket",))
        elif body.startswith("would terraform destroy the Bootstrap_Stack") or \
                body.startswith("would terraform apply force_destroy_state") or \
                body.startswith("would remove "):
            boot_lines += 1
        elif body.startswith("would terraform destroy "):
            actions.append(("tf_destroy",))
        else:
            raise AssertionError(f"unrecognised planned action: {line}")
    if boot_lines:
        assert boot_lines == 3
        actions.append(("bootstrap",))
    return actions


def actual_actions(log):
    out = []
    for _, d in muts(log):
        if d.startswith("stop-execution "):
            out.append(("stop", d.split(" ", 1)[1]))
        elif d.startswith("empty-bucket"):
            if ("empty-bucket",) not in out:  # several delete-objects batches count as one action
                out.append(("empty-bucket",))
        elif d == "tf_destroy_bootstrap":
            out.append(("bootstrap",))
        elif d.startswith("tf_destroy "):
            out.append(("tf_destroy",))
        else:
            raise AssertionError(f"unexpected mutating call: {d}")
    return out


# Feature: on-demand-launch, Property 7: Dry-run reports every planned action and performs zero mutating calls
# **Validates: Requirements 5.4, 5.5**
@PBT
@given(cs=cluster_states(clean=True), use_all=st.booleans())
def test_property_7_dry_run(cs, use_all):
    state, _, _ = cs
    flag = "--all" if use_all else ""
    with tempfile.TemporaryDirectory(prefix="np-td7-") as t:
        d1, d2 = Path(t) / "dry", Path(t) / "real"
        d1.mkdir()
        d2.mkdir()
        seed(d1 / "mock", state)
        seed(d2 / "mock", state)

        dry = run_mock(d1, f"np_teardown_run --dry-run {flag}; exit $?")
        assert dry.returncode == 0, (dry.stdout, dry.stderr)
        dlog = parse_log(d1 / "mock")
        assert muts(dlog) == []
        assert snapshot(d1 / "mock") == seeded_snapshot(state)

        real = run_mock(d2, f"np_teardown_run {flag}; exit $?")
        assert real.returncode == 0, (real.stdout, real.stderr)
        planned = planned_actions(dry.stdout)
        actual = actual_actions(parse_log(d2 / "mock"))
        assert len(set(planned)) == len(planned)
        assert planned == actual, (dry.stdout, actual)


# ---------------------------------------------------------------------------
# Property 8
# ---------------------------------------------------------------------------
repo_names = st.lists(
    word.map(lambda w: f"northpay/{w}"), min_size=1, max_size=3, unique=True
)
PERSISTENT_KINDS = {"bootstrap", "state-bucket", "ecr-repository"}


# Feature: on-demand-launch, Property 8: Persistent_Resources are excluded from the destroy/delete set unless --all is passed
# **Validates: Requirements 5.6, 5.7**
@PBT
@given(repos=repo_names, account=st.text(alphabet="0123456789", min_size=12, max_size=12), cs=cluster_states(clean=True))
def test_property_8_persistent_resources(repos, account, cs):
    state, _, _ = cs
    bucket = f"northpay-agent-tfstate-{account}"
    env = {"NP_ECR_REPOS": " ".join(repos), "NP_ACCOUNT_ID": account}
    with tempfile.TemporaryDirectory(prefix="np-td8-") as t:
        d = Path(t)
        seed(d / "mock", state)
        bdir = str(d / "bootstrap")

        plain = run_mock(d, "np_teardown_select_resources", env=env)
        assert plain.returncode == 0
        rows = [ln.split("|", 1) for ln in plain.stdout.splitlines() if ln]
        assert not [r for r in rows if r[0] in PERSISTENT_KINDS]
        ids = {r[1] for r in rows}
        assert bucket not in ids and bdir not in ids and not (ids & set(repos))
        assert any(r[0] == "env" for r in rows)  # session resources still selected
        assert ("cleanup", "sfn-executions") in map(tuple, rows)
        assert ("cleanup", "runbooks-bucket") in map(tuple, rows)

        full = run_mock(d, "np_teardown_select_resources --all", env=env)
        rows_all = {tuple(ln.split("|", 1)) for ln in full.stdout.splitlines() if ln}
        assert ("bootstrap", bdir) in rows_all
        assert ("state-bucket", bucket) in rows_all
        for repo in repos:
            assert ("ecr-repository", repo) in rows_all
        assert set(map(tuple, rows)) <= rows_all

        # Behaviour: a real run without --all never touches the Bootstrap_Stack
        # and makes no AWS delete calls (state bucket, ECR); with --all it does.
        run_mock(d, "np_teardown_run; exit $?", env=env)
        log = parse_log(d / "mock")
        assert not [x for _, x in muts(log) if "bootstrap" in x or x.startswith("aws ")]

        seed(d / "mock2", state)
        (d / "mock2" / "calls.log").write_text("")
        env2 = dict(env, NP_MOCK_DIR=str(d / "mock2"), NP_TF_ENV_DIR=str(d / "mock2" / "env"))
        r2 = run_bash(MOCK + "\nnp_teardown_run --all; exit $?", env={**BASE_ENV, **env2}, tmp_path=d)
        assert r2.returncode == 0, (r2.stdout, r2.stderr)
        log2 = parse_log(d / "mock2")
        assert [x for _, x in muts(log2) if x == "tf_destroy_bootstrap"] == ["tf_destroy_bootstrap"]


# ---------------------------------------------------------------------------
# Property 9
# ---------------------------------------------------------------------------
# Feature: on-demand-launch, Property 9: The Leftover_Report includes exactly the tagged resources present, and non-emptiness determines the exit code and output
# **Validates: Requirements 5.7, 5.8**
@PBT
@given(inv=leftover_inventories())
def test_property_9_leftover_report(inv):
    files, expected = inv
    call = (
        'np_leftover_report; rc=$?; echo "RC=$rc"; i=0; '
        'while [ "$i" -lt "${#LEFTOVER_TYPE[@]}" ]; do '
        'echo "ENTRY|${LEFTOVER_TYPE[$i]}|${LEFTOVER_ID[$i]}|${LEFTOVER_SUGGESTION[$i]}"; i=$((i+1)); done'
    )
    with tempfile.TemporaryDirectory(prefix="np-td9-") as t:
        d = Path(t)
        seed(d / "mock", files)
        r = run_mock(d, call)
        assert r.returncode == 0, r.stderr
        out = r.stdout
        rc = int(re.search(r"^RC=(\d+)$", out, re.M).group(1))
        entries = [ln.split("|", 3)[1:] for ln in out.splitlines() if ln.startswith("ENTRY|")]

        assert [(c, i) for c, i, _ in entries] == expected
        assert all(s == suggestion(c, i) for c, i, s in entries)
        assert rc == (1 if expected else 0)
        # Untagged resources never appear anywhere in the output.
        assert "UNT-" not in out
        delete_lines = [ln for ln in out.splitlines() if ln.startswith("    delete:")]
        assert len(delete_lines) == len(expected)
        for cat, ident in expected:
            assert f"  {cat}  {ident}" in out
            assert f"    delete: {suggestion(cat, ident)}" in out
        if expected:
            assert f"{len(expected)} resource(s) still present" in out
        else:
            assert "no tagged resources" in out
            assert entries == []


# Agent examples: each agent category shows up with the right identifier.
def test_property_9_agent_categories_example():
    cats = ["lambda_function", "state_machine", "dynamodb_table", "s3_bucket",
            "bedrock_knowledge_base", "s3vectors_bucket"]
    files, expected = {}, []
    for cat in cats:
        ident = "northpay-cloudops-x" if cat == "s3vectors_bucket" else f"id-{cat}"
        files[f"lo_{cat}"] = [f"tagged {stored_id(cat, ident)}"]
        expected.append((cat, ident))
    with tempfile.TemporaryDirectory(prefix="np-td9e-") as t:
        d = Path(t)
        seed(d / "mock", files)
        r = run_mock(d, "np_leftover_report; echo RC=$?")
        assert "RC=1" in r.stdout
        for cat, ident in expected:
            assert f"  {cat}  {ident}" in r.stdout
            assert f"    delete: {suggestion(cat, ident)}" in r.stdout


# ---------------------------------------------------------------------------
# Property 10
# ---------------------------------------------------------------------------
# Feature: on-demand-launch, Property 10: Teardown is idempotent — a second run over an already-torn-down state changes nothing
# **Validates: Requirements 5.9, 5.10**
@PBT
@given(cs=cluster_states(clean=True), extra=leftover_inventories(exclude=("state_machine",)))
def test_property_10_idempotent(cs, extra):
    state, _, _ = cs
    files, _ = extra
    state = {**state, **files}
    with tempfile.TemporaryDirectory(prefix="np-td10-") as t:
        d = Path(t)
        seed(d / "mock", state)
        first = run_mock(d, "np_teardown_run; exit $?")
        snap1, seq1 = snapshot(d / "mock"), last_seq(d / "mock")
        second = run_mock(d, "np_teardown_run; exit $?")
        snap2 = snapshot(d / "mock")
        log = parse_log(d / "mock")

        assert snap1 == snap2
        assert first.returncode == second.returncode
        assert [x for s, x in muts(log) if s > seq1] == []
        # Session-side state is fully cleaned by the first run.
        for f in ("sfn_exec", "versions", "markers", "tf_state", "lo_state_machine"):
            assert snap1[f] == [""], f


# Feature: on-demand-launch, Property 10: Teardown is idempotent — a second run over an already-torn-down state changes nothing
# **Validates: Requirements 5.9, 5.10**
@PBT
@given(cs=cluster_states(clean=True))
def test_property_10_idempotent_with_all_state_only(cs):
    """With --all a second run changes nothing and makes zero mutating calls
    (the bootstrap state is empty after the first run, so that step is skipped)."""
    state, _, _ = cs
    with tempfile.TemporaryDirectory(prefix="np-td10b-") as t:
        d = Path(t)
        seed(d / "mock", state)
        first = run_mock(d, "np_teardown_run --all; exit $?")
        snap1, seq1 = snapshot(d / "mock"), last_seq(d / "mock")
        assert (d / "mock" / "boot_state").read_text().strip() == ""
        second = run_mock(d, "np_teardown_run --all; exit $?")
        log = parse_log(d / "mock")
        assert snapshot(d / "mock") == snap1
        assert [x for s, x in muts(log) if s > seq1] == []
        assert first.returncode == second.returncode
        assert "already destroyed" in second.stdout
