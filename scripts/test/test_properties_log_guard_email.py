"""Property tests for np_valid_email, np_log, and np_account_guard.

Drives scripts/lib/common.sh through the run_bash harness. Set REPO_ROOT to
run against another repository.
"""
import os
import re
import shlex
import tempfile
from pathlib import Path

from hypothesis import HealthCheck, given, settings, strategies as st

from conftest import run_bash

PBT = settings(
    max_examples=100,
    deadline=None,
    suppress_health_check=[HealthCheck.too_slow],
)

# ASCII only so the Python oracle and bash [:space:] agree on whitespace.
WS = " \t\n\r\x0b\x0c"
EMAIL_ALPHABET = st.sampled_from(list("abcXYZ019.-_+@") + list(WS))
EMAIL_SHAPED = st.builds(
    lambda local, dom_a, dom_b: f"{local}@{dom_a}.{dom_b}",
    st.text(alphabet="abc._+-", min_size=0, max_size=6),
    st.text(alphabet="abc-", min_size=0, max_size=6),
    st.text(alphabet="abc", min_size=0, max_size=4),
)


def expected_email(s: str) -> bool:
    """Independent oracle: one '@', no whitespace, non-empty local, and a '.'
    in the domain with at least one character on each side."""
    if not s or any(c in WS for c in s) or s.count("@") != 1:
        return False
    local, domain = s.split("@")
    if not local:
        return False
    return any(
        0 < i < len(domain) - 1 and domain[i] == "." for i in range(len(domain))
    )


# Feature: on-demand-launch, Property 13: Email validation accepts exactly the strings with an `@` and a `.` in the domain part, rejecting all others
# **Validates: Requirements 8.4**
@PBT
@given(st.one_of(st.text(alphabet=EMAIL_ALPHABET, max_size=14), EMAIL_SHAPED))
def test_property_13_email_validation(candidate):
    r = run_bash('np_valid_email "$CANDIDATE"', env={"CANDIDATE": candidate})
    assert (r.returncode == 0) == expected_email(candidate), repr(candidate)


def test_property_13_empty_string_rejected():
    assert run_bash("np_valid_email ''").returncode != 0
    assert run_bash("np_valid_email").returncode != 0


TOKEN = st.text(alphabet="abcdefghijklmnopqrstuvwxyz-", min_size=1, max_size=10)
ACCOUNT = st.text(alphabet="0123456789", min_size=12, max_size=12)
REGION = st.from_regex(r"[a-z]{2}-[a-z]{4,9}-[1-9]", fullmatch=True)
COST = st.one_of(
    st.just(""),
    st.from_regex(r"[0-9]{1,3}\.[0-9]{2}", fullmatch=True),
)
ENTRY = st.tuples(TOKEN, ACCOUNT, REGION, COST)


# Feature: on-demand-launch, Property 14: The run log is append-only and field-preserving
# **Validates: Requirements 9.4**
@PBT
@given(st.lists(ENTRY, min_size=1, max_size=6), st.lists(st.text(alphabet="abc 12-", min_size=1, max_size=20), max_size=3))
def test_property_14_run_log_append_only(entries, preexisting):
    with tempfile.TemporaryDirectory(prefix="np-log-") as d:
        log = Path(d) / "launch.log"
        # Existing content must survive untouched.
        before = "".join(line + "\n" for line in preexisting)
        log.write_text(before)

        calls = []
        for sub, acct, region, cost in entries:
            calls.append(
                f"NP_ACCOUNT_ID={acct} NP_REGION={region} "
                f"np_log {shlex.quote(sub)} {shlex.quote(cost)}"
            )
        r = run_bash("\n".join(calls), env={"NP_LOG_FILE": str(log)})
        assert r.returncode == 0, r.stderr

        text = log.read_text()
        assert text.startswith(before)
        lines = text[len(before):].splitlines()
        assert len(lines) == len(entries)
        ts = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        for line, (sub, acct, region, cost) in zip(lines, entries):
            fields = line.split(" ")
            assert ts.match(fields[0]), line
            assert fields[1:] == [
                sub,
                f"account={acct}",
                f"region={region}",
                f"cost_estimate={cost or 'NA'}",
            ], line


# Feature: on-demand-launch, Property 15: The account-change guard triggers confirmation if and only if the recorded and current accounts differ
# **Validates: Requirements 9.6**
@PBT
@given(
    st.one_of(st.none(), ACCOUNT),
    ACCOUNT,
    st.booleans(),
    st.sampled_from(["yes", "no"]),
)
def test_property_15_account_guard(recorded, current, same, reply):
    if recorded is not None and same:
        current = recorded
    with tempfile.TemporaryDirectory(prefix="np-guard-") as d:
        log = Path(d) / "launch.log"
        if recorded is not None:
            log.write_text(
                f"2026-01-01T00:00:00Z up account={recorded} region=us-east-2 cost_estimate=1.00\n"
            )
        needs_confirm = recorded is not None and recorded != current
        env = {"NP_LOG_FILE": str(log), "NP_ACCOUNT_ID": current, "NP_INTERACTIVE": "1"}
        r = run_bash("np_account_guard", env=env, stdin=reply + "\n")

        if not needs_confirm:
            # Silent pass: no output, no prompt, even without input.
            assert r.returncode == 0, r.stderr
            assert r.stdout == "" and r.stderr == ""
            r2 = run_bash("np_account_guard", env={**env, "NP_INTERACTIVE": "0"})
            assert r2.returncode == 0 and r2.stdout == ""
        else:
            assert recorded in r.stdout and current in r.stdout
            assert "Type \"yes\"" in r.stdout
            assert (r.returncode == 0) == (reply == "yes")
            # Non-interactive without --yes never auto-confirms.
            r2 = run_bash("np_account_guard", env={**env, "NP_INTERACTIVE": "0"})
            assert r2.returncode != 0
