"""Static checks on README.md cost documentation.
Feature: on-demand-launch. Validates: Requirements 7.4, 8.6, 10.1, 10.2, 10.3, 10.4, 10.5, 10.6
Numbers are checked strictly; prose is checked by case-insensitive key tokens.
"""
import os
import re
import subprocess
from pathlib import Path

REPO_ROOT = Path(os.environ.get("REPO_ROOT", Path(__file__).resolve().parents[2]))
README = REPO_ROOT / "README.md"
START = "<!-- COST_TABLE_START -->"
END = "<!-- COST_TABLE_END -->"


def _text():
    return README.read_text()


def _conf(path, key):
    m = re.search(rf"^{key}=(\S+)", path.read_text(), re.M)
    assert m, f"{key} not in {path}"
    return m.group(1)


def _price_var(name):
    m = re.search(rf'^{name}="([^"]+)"', (REPO_ROOT / "scripts" / "price-table.sh").read_text(), re.M)
    assert m, f"{name} not in price-table.sh"
    return m.group(1)


def test_cost_table_markers_exactly_once():
    lines = _text().splitlines()
    assert lines.count(START) == 1
    assert lines.count(END) == 1
    assert lines.index(START) < lines.index(END)


def test_cost_table_equals_render_output():
    out = subprocess.run(
        ["bash", str(REPO_ROOT / "scripts" / "render_readme_cost_table.sh")],
        capture_output=True, text=True, check=True, cwd=REPO_ROOT,
    ).stdout
    text = _text()
    between = text.split(START, 1)[1].split(END, 1)[0]
    assert between.strip("\n") == out.strip("\n")


def test_price_region_and_date_documented():
    text = _text()
    region = _price_var("PRICE_REGION")
    verified = _price_var("PRICE_LAST_VERIFIED")
    assert region in text
    assert verified in text


def test_idle_and_session_and_budget_numbers_match_conf():
    text = _text()
    low = text.lower()
    conf = REPO_ROOT / "scripts" / "budget.conf"
    session = _conf(conf, "MAX_SESSION_COST_USD")
    budget = _conf(conf, "MONTHLY_BUDGET_LIMIT_USD")
    assert "idle" in low and "$1.00" in text and "month" in low
    assert re.search(rf"max session cost[^\n]*\${re.escape(session)}\b(?!\.\d)", low.replace("$", "$")), \
        "Max_Session_Cost value missing"
    assert re.search(rf"monthly budget[^\n]*\${re.escape(budget)}\b(?!\.\d)", low), "budget value missing"
    assert session == "5" and budget == "25"


def test_budget_thresholds_and_forecast():
    low = _text().lower()
    for t in ("50%", "80%", "100%"):
        assert t in low
    assert "actual" in low and "forecast" in low


def test_alert_lag_and_no_stop_note():
    low = _text().lower()
    assert re.search(r"24[- ]hours?", low)
    assert "lag" in low
    assert re.search(r"do(es)? not stop|doesn't stop|don't stop", low)


def test_command_sequence_in_order():
    text = _text()
    cmds = [
        "./launch.sh preflight",
        "./launch.sh bootstrap",
        "./launch.sh up",
        "./launch.sh status",
        "./teardown.sh",
        "./teardown.sh --all",
    ]
    pos = -1
    for c in cmds:
        i = text.find(c, pos + 1)
        assert i > pos, f"{c!r} missing or out of order"
        pos = i


def test_poc_shortcuts_section_lists_alternatives():
    text = _text()
    m = re.search(r"^#+ .*POC shortcuts.*?\n(.*?)(?=^#+ |\Z)", text, re.M | re.S | re.I)
    assert m, "POC shortcuts section missing"
    body = m.group(1).lower()
    assert "production" in body
    for token in ("s3 vectors", "opensearch", "environment", "region", "force_destroy", "aes256", "kms"):
        assert token in body, f"shortcut {token!r} not listed"
    rows = [l for l in body.splitlines() if l.startswith("|") and not set(l) <= set("|- ")]
    assert len(rows) >= 7  # header plus at least six shortcuts
