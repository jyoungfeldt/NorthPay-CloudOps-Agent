"""Shared pytest helpers for driving scripts/lib/common.sh from Python.

Set REPO_ROOT in the environment to run the same tests against another
repository (for example northpay-cloudops-agent). It defaults to the repo
that contains this file.
"""
import os
import subprocess
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
DEFAULT_REPO_ROOT = HERE.parent.parent
STUB_SH = HERE / "stub_aws.sh"


def repo_root() -> Path:
    return Path(os.environ.get("REPO_ROOT") or DEFAULT_REPO_ROOT).resolve()


def write_stub_file(path, responses):
    """Write canned responses.

    responses: dict mapping an args prefix to (exit_code, stdout), or a list
    of (prefix, exit_code, stdout) tuples when order matters. Newlines in
    stdout are encoded as \\n.
    """
    items = (
        [(k, v[0], v[1]) for k, v in responses.items()]
        if isinstance(responses, dict)
        else list(responses)
    )
    lines = []
    for key, rc, out in items:
        out = str(out).replace("\\", "\\\\").replace("\n", "\\n").replace("\t", " ")
        lines.append(f"{key}\t{rc}\t{out}")
    Path(path).write_text("\n".join(lines) + ("\n" if lines else ""))


def run_bash(call, env=None, stub=None, stdin=None, root=None, tmp_path=None):
    """Run `call` in a bash subprocess after sourcing scripts/lib/common.sh.

    call:  bash snippet to execute after sourcing.
    env:   extra environment variables.
    stub:  None for no stub (real np_aws_call), a path to a stub file, or a
           dict/list passed to write_stub_file. When given, the stub is
           defined before common.sh is sourced and calls are recorded to
           the file named in the returned result's `.calls_file`.
    root:  repo root override (defaults to REPO_ROOT env or this repo).
    """
    root = Path(root) if root else repo_root()
    full_env = dict(os.environ)
    full_env["REPO_ROOT"] = str(root)
    full_env.pop("NP_REPO_ROOT", None)
    full_env.setdefault("NP_INTERACTIVE", "0")
    # Keep the run log out of the repository tree by default.
    import tempfile

    work = Path(tmp_path) if tmp_path else Path(tempfile.mkdtemp(prefix="np-test-"))
    full_env.setdefault("NP_LOG_FILE", str(work / "launch.log"))
    calls_file = work / "aws_calls.txt"

    prelude = ""
    if stub is not None:
        if isinstance(stub, (str, Path)):
            stub_file = Path(stub)
        else:
            stub_file = work / "aws_stub.tsv"
            write_stub_file(stub_file, stub)
        full_env["NP_STUB_FILE"] = str(stub_file)
        full_env["NP_STUB_CALLS"] = str(calls_file)
        prelude = f'. "{STUB_SH}"\n'
    if env:
        full_env.update({k: str(v) for k, v in env.items()})

    script = f'{prelude}. "{root}/scripts/lib/common.sh" || exit 99\n{call}\n'
    result = subprocess.run(
        ["bash", "-c", script],
        env=full_env,
        input=stdin,
        capture_output=True,
        text=True,
        timeout=60,
    )
    result.calls_file = calls_file
    result.calls = calls_file.read_text().splitlines() if calls_file.exists() else []
    result.log_file = Path(full_env["NP_LOG_FILE"])
    return result


@pytest.fixture
def bash(tmp_path):
    """Callable fixture: bash(call, env=None, stub=None, stdin=None)."""

    def _run(call, env=None, stub=None, stdin=None):
        return run_bash(call, env=env, stub=stub, stdin=stdin, tmp_path=tmp_path)

    return _run


@pytest.fixture
def aws_stub(tmp_path):
    """Create a canned-response file; returns a function taking the responses."""

    def _make(responses):
        path = tmp_path / "aws_stub.tsv"
        write_stub_file(path, responses)
        return path

    return _make
