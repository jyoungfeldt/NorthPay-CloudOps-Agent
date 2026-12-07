"""Property tests for np_estimate_cost, np_price_table_lookup, and np_cost_gate.

Drives scripts/lib/common.sh through the run_bash harness. Set REPO_ROOT to
run against another repository.
"""
import re
from decimal import Decimal

from hypothesis import HealthCheck, given, settings, strategies as st

from conftest import run_bash

PBT = settings(
    max_examples=100,
    deadline=None,
    suppress_health_check=[HealthCheck.too_slow],
)

# Mirror of the agent scripts/price-table.sh (the oracle's source of truth).
PRICE_REGION = "us-east-2"
PRICES = {
    "bedrock_nova_lite_input_1k": ("1K-input-tokens", Decimal("0.00006")),
    "bedrock_nova_lite_output_1k": ("1K-output-tokens", Decimal("0.00024")),
    "s3_vectors_storage_gb": ("GB-hour", Decimal("0.0000822")),
    "s3_vectors_query_1k": ("1K-queries", Decimal("0.0025")),
    "step_functions_1k_transitions": ("1K-state-transitions", Decimal("0.025")),
    "dynamodb_wru_1k": ("1K-write-request-units", Decimal("0.000625")),
    "dynamodb_rru_1k": ("1K-read-request-units", Decimal("0.000125")),
    "lambda_requests_1k": ("1K-requests", Decimal("0.0002")),
    "lambda_gb_second": ("GB-second", Decimal("0.0000166667")),
    "opensearch_ocu": ("OCU-hour", Decimal("0.24")),
}
TOL = Decimal("0.000002")  # 6-decimal rounding of one printed value


def parse_estimate(stdout):
    lines, hourly, session = [], None, None
    for row in stdout.strip().splitlines():
        parts = row.split("|")
        if parts[0] == "hourly_total":
            hourly = Decimal(parts[1])
        elif parts[0] == "session_total":
            session = Decimal(parts[1])
        else:
            lines.append((parts[0], Decimal(parts[1]), Decimal(parts[2]), Decimal(parts[3])))
    return lines, hourly, session


# Entries: (name, qty, override_price_or_None). Quantities are non-negative
# integers; override prices have up to 4 decimals.
entry_st = st.tuples(
    st.sampled_from(sorted(PRICES)),
    st.integers(min_value=0, max_value=50),
    st.one_of(
        st.none(),
        st.decimals(min_value=0, max_value=5, places=4, allow_nan=False, allow_infinity=False),
    ),
)
hours_st = st.one_of(
    st.integers(min_value=1, max_value=200).map(str),
    st.decimals(min_value=Decimal("0.01"), max_value=100, places=2).map(str),
).filter(lambda h: Decimal(h) > 0)


# Feature: on-demand-launch, Property 1: Cost estimate equals the sum of enabled line items, and scales linearly with hours
@PBT
@given(entries=st.lists(entry_st, min_size=0, max_size=8), hours=hours_st)
def test_property_1_estimate_sum_and_linearity(entries, hours):
    """**Validates: Requirements 3.1, 3.2, 4.10, 7.2, 11.4**"""
    parts = []
    for name, qty, override in entries:
        parts.append(f"{name}:{qty}" + (f":{override}" if override is not None else ""))
    r = run_bash(
        'np_estimate_cost "$H"',
        env={"NP_ENABLED_COMPONENTS": " ".join(parts), "NP_REGION": PRICE_REGION, "H": hours},
    )
    assert r.returncode == 0, r.stderr
    lines, hourly, session = parse_estimate(r.stdout)
    assert len(lines) == len(entries)

    expected_hourly = Decimal(0)
    for (name, qty, override), (lname, lprice, lqty, ltotal) in zip(entries, lines):
        price = override if override is not None else PRICES[name][1]
        assert lname == name
        assert abs(lprice - price) <= TOL
        assert lqty == qty
        assert abs(ltotal - price * qty) <= TOL
        expected_hourly += price * qty

    assert abs(hourly - expected_hourly) <= TOL
    assert abs(session - expected_hourly * Decimal(hours)) <= TOL


# Feature: on-demand-launch, Property 1: Cost estimate equals the sum of enabled line items, and scales linearly with hours
@PBT
@given(
    entries=st.lists(entry_st, min_size=1, max_size=5),
    h1=st.integers(min_value=1, max_value=50),
    k=st.integers(min_value=1, max_value=10),
)
def test_property_1_session_scales_linearly_with_hours(entries, h1, k):
    """**Validates: Requirements 3.1, 3.2**"""
    comps = " ".join(
        f"{n}:{q}" + (f":{o}" if o is not None else "") for n, q, o in entries
    )
    env = {"NP_ENABLED_COMPONENTS": comps, "NP_REGION": PRICE_REGION}
    a = run_bash(f"np_estimate_cost {h1}", env=env)
    b = run_bash(f"np_estimate_cost {h1 * k}", env=env)
    assert a.returncode == 0 and b.returncode == 0
    _, ha, sa = parse_estimate(a.stdout)
    _, hb, sb = parse_estimate(b.stdout)
    assert ha == hb
    # Both session totals are rounded once; k * rounding error bounds the gap.
    assert abs(sb - sa * k) <= TOL * (k + 1)


# Feature: on-demand-launch, Property 2: Region fallback in the Price_Table is total and marks a warning exactly on miss
region_st = st.one_of(
    st.just(PRICE_REGION),
    st.just(""),
    st.sampled_from(["us-east-1", "eu-north-1", "US-EAST-2", " us-east-2", "us-east-2 "]),
    st.text(
        alphabet=st.characters(blacklist_categories=("Cs",), blacklist_characters="\x00"),
        max_size=20,
    ),
)


@PBT
@given(region=region_st)
def test_property_2_region_fallback_and_warning(region):
    """**Validates: Requirements 3.8**"""
    # Direct call (output to a file) so the flag is set in the current shell.
    call = (
        'np_price_table_lookup "$R" > "$OUT_FILE"; rc=$?\n'
        'echo "RC=$rc"; echo "WARN=$NP_PRICE_REGION_WARNING"\n'
        'echo "---"; cat "$OUT_FILE"'
    )
    import tempfile, os

    with tempfile.TemporaryDirectory() as d:
        r = run_bash(call, env={"R": region, "OUT_FILE": os.path.join(d, "rows.txt")})
    assert r.returncode == 0, r.stderr
    head, rows = r.stdout.split("---\n", 1)
    assert "RC=0" in head
    expected_warn = "0" if region == PRICE_REGION else "1"
    assert f"WARN={expected_warn}" in head

    got = [row.split("|") for row in rows.splitlines()]
    assert got, "row set must be non-empty"
    expected = [[n, u, str(p)] for n, (u, p) in PRICES.items()]
    assert len(got) == len(expected)
    for g, e in zip(got, expected):
        assert g[0] == e[0] and g[1] == e[1]
        assert Decimal(g[2]) == Decimal(e[2])


# Feature: on-demand-launch, Property 3: Cost-limit gate refuses exactly when the estimate exceeds the limit without an authorized override
cost_st = st.decimals(
    min_value=0, max_value=500, places=6, allow_nan=False, allow_infinity=False
).map(lambda d: format(d, "f"))
# Bias toward the boundary by sometimes reusing the same value.
pair_st = st.one_of(
    st.tuples(cost_st, cost_st),
    cost_st.map(lambda c: (c, c)),
)
confirm_st = st.sampled_from(["stdin_yes", "stdin_other", "assume_yes", "none"])


@PBT
@given(pair=pair_st, override=st.sampled_from(["0", "1"]), confirm=confirm_st)
def test_property_3_cost_gate(pair, override, confirm):
    """**Validates: Requirements 3.4**"""
    estimate, limit = pair
    env = {"NP_ASSUME_YES": "0", "NP_INTERACTIVE": "0"}
    stdin = None
    if confirm == "stdin_yes":
        env["NP_INTERACTIVE"] = "1"
        stdin = "yes\n"
    elif confirm == "stdin_other":
        env["NP_INTERACTIVE"] = "1"
        stdin = "no\n"
    elif confirm == "assume_yes":
        env["NP_ASSUME_YES"] = "1"
    r = run_bash(f'np_cost_gate "{estimate}" "{limit}" "{override}"', env=env, stdin=stdin)

    confirmed = confirm in ("stdin_yes", "assume_yes")
    exceeds = Decimal(estimate) > Decimal(limit)
    expected_allowed = (not exceeds) or (override == "1" and confirmed)
    assert (r.returncode == 0) == expected_allowed, (r.returncode, r.stdout, r.stderr)
    if not expected_allowed:
        assert r.returncode == 1


# Feature: on-demand-launch, Property 1: Cost estimate equals the sum of enabled line items, and scales linearly with hours
@PBT
@given(
    agent=st.decimals(min_value=0, max_value=50, places=4, allow_nan=False, allow_infinity=False),
    sibling=st.decimals(min_value=0, max_value=50, places=4, allow_nan=False, allow_infinity=False),
)
def test_property_1_combined_session_sum(agent, sibling):
    """**Validates: Requirements 11.4** Combined hourly cost is the sum of both estimates."""
    r = run_bash(
        f'np_print_combined_cost "{agent}"',
        env={"NP_SIBLING_ACTIVE": "1", "NP_SIBLING_HOURLY_USD": str(sibling)},
    )
    assert r.returncode == 0, r.stderr
    m = re.search(r"Combined:\s+\$([0-9.]+)/hour", r.stdout)
    assert m, r.stdout
    assert abs(Decimal(m.group(1)) - (agent + sibling)) <= Decimal("0.0001")


def test_property_1_combined_silent_when_sibling_inactive():
    r = run_bash('np_print_combined_cost "0.5"', env={"NP_SIBLING_ACTIVE": "0"})
    assert r.returncode == 0 and r.stdout == ""
