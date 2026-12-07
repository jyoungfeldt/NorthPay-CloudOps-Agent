"""Smoke tests for the harness itself (Requirement 1.6)."""
from hypothesis import given, settings, strategies as st


def test_common_sources_and_repo_root_override(bash, tmp_path):
    from conftest import repo_root

    r = bash('echo "$NP_REPO_ROOT"')
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip() == str(repo_root())


def test_stub_resolves_account_and_region(bash):
    r = bash(
        'np_resolve_account_and_region && echo "$NP_ACCOUNT_ID $NP_REGION"',
        env={"AWS_REGION": "us-east-2"},
        stub={"sts get-caller-identity": (0, "123456789012\tarn:aws:iam::123456789012:user/x")},
    )
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip() == "123456789012 us-east-2"
    assert r.calls and r.calls[0].startswith("sts get-caller-identity")


def test_unmatched_stub_call_fails(bash):
    r = bash("np_aws_call ec2 describe-vpcs", stub={})
    assert r.returncode == 127
    assert "no canned response" in r.stderr


@settings(max_examples=100, deadline=None)
@given(st.text(alphabet=st.characters(min_codepoint=33, max_codepoint=126, blacklist_characters="\\'\"`$!"), min_size=1, max_size=20))
def test_np_valid_email_rejects_missing_at(s):
    # Smoke check that Hypothesis can drive the bash functions.
    from conftest import run_bash

    if "@" in s:
        return
    assert run_bash(f"np_valid_email '{s}'").returncode != 0
