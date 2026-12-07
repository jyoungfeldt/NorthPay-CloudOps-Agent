# shellcheck shell=bash
# NorthPay on-demand launch: shared helpers for launch.sh and teardown.sh.
#
# Sibling copy: northpay-eks-platform/scripts/lib/common.sh.
# Forked from the sibling on 2026-12-04 (agent-specific teardown, leftover
# report and preflight differ; the shared helpers are kept in step by hand,
# Requirement 11.3). The agent copy has no runtime dependency on the sibling.
#
# Rules:
#   - Bash 3.2 only (macOS system bash): no associative arrays, mapfile,
#     case-conversion expansions, or namerefs.
#   - Every AWS call goes through np_aws_call so tests can override it.
#   - No account ID or Region is hardcoded. Both come from the caller's
#     credentials and AWS_REGION / --region.
#
# This file is meant to be sourced, so it does not set shell options.

# ---------------------------------------------------------------------------
# Locations
# ---------------------------------------------------------------------------
# REPO_ROOT may be set by the caller (tests do). Otherwise derive it from the
# location of this file (scripts/lib/common.sh -> repo root).
if [ -z "${NP_REPO_ROOT:-}" ]; then
  if [ -n "${REPO_ROOT:-}" ]; then
    NP_REPO_ROOT="$REPO_ROOT"
  else
    NP_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  fi
fi
NP_LOG_FILE="${NP_LOG_FILE:-$NP_REPO_ROOT/.northpay-launch.log}"

# Set to 1 by the CLI when the user passes --yes.
NP_ASSUME_YES="${NP_ASSUME_YES:-0}"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
np_err() {
  echo "ERROR: $*" >&2
}

np_info() {
  echo "$*"
}

# ---------------------------------------------------------------------------
# np_aws_call: the only place the aws CLI is invoked.
# Tests (or callers) may redefine this function before or after sourcing.
# ---------------------------------------------------------------------------
if ! type np_aws_call >/dev/null 2>&1; then
  np_aws_call() {
    aws "$@"
  }
fi

# ---------------------------------------------------------------------------
# np_resolve_account_and_region [--region R]
# Sets NP_ACCOUNT_ID, NP_REGION, NP_IDENTITY_ARN. Returns non-zero (does not
# call exit, so the caller decides) with a message on failure.
# ---------------------------------------------------------------------------
np_resolve_account_and_region() {
  local region_arg=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --region)
        if [ $# -lt 2 ] || [ -z "$2" ]; then
          np_err "--region requires a value."
          return 1
        fi
        region_arg="$2"
        shift 2
        ;;
      --region=*)
        region_arg="${1#--region=}"
        shift
        ;;
      *)
        shift
        ;;
    esac
  done

  if [ -n "$region_arg" ]; then
    NP_REGION="$region_arg"
  else
    NP_REGION="${AWS_REGION:-}"
  fi
  if [ -z "$NP_REGION" ]; then
    np_err "AWS Region is not set. Set the AWS_REGION environment variable or pass --region."
    return 1
  fi
  export AWS_REGION="$NP_REGION"

  local out rc
  out="$(np_aws_call sts get-caller-identity --query '[Account,Arn]' --output text 2>&1)"
  rc=$?
  if [ $rc -ne 0 ]; then
    np_err "Could not read AWS credentials (sts get-caller-identity failed)."
    np_err "Run 'aws login' (or 'aws sso login --profile <profile>' / refresh the profile in AWS_PROFILE), then retry."
    return 1
  fi

  NP_ACCOUNT_ID="$(echo "$out" | awk '{print $1}')"
  NP_IDENTITY_ARN="$(echo "$out" | awk '{print $2}')"
  case "$NP_ACCOUNT_ID" in
    ''|*[!0-9]*)
      np_err "Unexpected response from sts get-caller-identity. Run 'aws login' or refresh the profile in AWS_PROFILE."
      return 1
      ;;
  esac
  export NP_ACCOUNT_ID NP_REGION NP_IDENTITY_ARN
  return 0
}

# ---------------------------------------------------------------------------
# np_log SUBCOMMAND [COST_ESTIMATE] [RESULT]
# Appends one line:
#   <iso8601> <subcommand> account=<id> region=<region> cost_estimate=<usd|NA> [result=failed]
# Uses >> only, so earlier lines are never rewritten.
# ---------------------------------------------------------------------------
np_log() {
  local sub="${1:-unknown}" cost="${2:-}" result="${3:-}"
  local ts line
  [ -z "$cost" ] && cost="NA"
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  line="$ts $sub account=${NP_ACCOUNT_ID:-NA} region=${NP_REGION:-NA} cost_estimate=$cost"
  if [ "$result" = "failed" ]; then
    line="$line result=failed"
  fi
  printf '%s\n' "$line" >>"$NP_LOG_FILE"
}

# ---------------------------------------------------------------------------
# np_confirm PROMPT
# Returns 0 only when the user types exactly "yes".
#   - NP_ASSUME_YES=1 (--yes) returns 0 without reading input.
#   - Without --yes, a non-interactive stdin is refused (never an implicit yes).
#     NP_INTERACTIVE=1 forces reading from stdin (used by tests); NP_INTERACTIVE=0
#     forces refusal. When unset, interactivity is detected with [ -t 0 ].
# ---------------------------------------------------------------------------
np_confirm() {
  local prompt="${1:-Continue?}" reply interactive
  if [ "$NP_ASSUME_YES" = "1" ]; then
    echo "$prompt (auto-confirmed by --yes)"
    return 0
  fi
  interactive="${NP_INTERACTIVE:-}"
  if [ -z "$interactive" ]; then
    if [ -t 0 ]; then interactive=1; else interactive=0; fi
  fi
  if [ "$interactive" != "1" ]; then
    np_err "Confirmation required but input is not interactive. Re-run with --yes to confirm explicitly."
    return 1
  fi
  printf '%s Type "yes" to continue: ' "$prompt"
  if ! IFS= read -r reply; then
    echo
    return 1
  fi
  [ "$reply" = "yes" ]
}

# ---------------------------------------------------------------------------
# np_last_logged_account: prints the account ID from the last log line that
# has one, or nothing when there is no usable prior entry.
# ---------------------------------------------------------------------------
np_last_logged_account() {
  [ -f "$NP_LOG_FILE" ] || return 0
  grep -o 'account=[0-9][0-9]*' "$NP_LOG_FILE" | tail -n 1 | sed 's/^account=//'
}

# ---------------------------------------------------------------------------
# np_account_guard
# Compares the last logged account with NP_ACCOUNT_ID. Silent and returns 0
# when there is no prior entry or the IDs match. On mismatch, prints both IDs
# and asks for confirmation (returns non-zero if declined).
# ---------------------------------------------------------------------------
np_account_guard() {
  local last
  last="$(np_last_logged_account)"
  if [ -z "$last" ] || [ "$last" = "${NP_ACCOUNT_ID:-}" ]; then
    return 0
  fi
  echo "WARNING: the target account changed since the last run in this repository."
  echo "  Last logged account: $last"
  echo "  Current account:     ${NP_ACCOUNT_ID:-unknown}"
  np_confirm "Continue with the current account?"
}

# ---------------------------------------------------------------------------
# np_valid_email ADDRESS
# Returns 0 for local@domain.tld (no whitespace or extra '@', a '.' in the
# domain with characters on both sides). Same rule as the Terraform
# validation on budget_email. The empty string is always rejected.
# ---------------------------------------------------------------------------
np_valid_email() {
  local addr="${1:-}"
  local re='^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
  [ -n "$addr" ] || return 1
  [[ "$addr" =~ $re ]]
}

# ---------------------------------------------------------------------------
# Pricing and cost gate
# ---------------------------------------------------------------------------
# Load the Price_Table (PRICE_REGION, PRICE_NAME[], PRICE_UNIT[], PRICE_USD[])
# and the budget limits (MAX_SESSION_COST_USD, MONTHLY_BUDGET_LIMIT_USD).
# Both files live under NP_REPO_ROOT/scripts. Missing files are not fatal at
# source time, so tests can source this library alone; the functions below
# report an error when the data they need is absent.
if [ -f "$NP_REPO_ROOT/scripts/price-table.sh" ]; then
  # shellcheck source=/dev/null
  . "$NP_REPO_ROOT/scripts/price-table.sh"
fi
if [ -f "$NP_REPO_ROOT/scripts/budget.conf" ]; then
  # shellcheck source=/dev/null
  . "$NP_REPO_ROOT/scripts/budget.conf"
fi

# Set by np_price_table_lookup: 1 when the requested Region had no rows and
# the PRICE_REGION rows were used instead, otherwise 0. It is a plain shell
# variable, so read it after calling the function directly (not inside $( )).
NP_PRICE_REGION_WARNING=0

# ---------------------------------------------------------------------------
# np_price_table_lookup REGION
# Prints one row per component: name|unit|unit_price_usd
# Only PRICE_REGION has rows. Any other Region (including empty) falls back
# to PRICE_REGION's rows and sets NP_PRICE_REGION_WARNING=1; a Region with its
# own rows sets it to 0. The row set is never empty when the table is loaded.
# Returns 1 (and prints nothing) only if the Price_Table itself is missing.
# ---------------------------------------------------------------------------
np_price_table_lookup() {
  local region="${1:-}" i n
  n=${#PRICE_NAME[@]}
  if [ -z "${PRICE_REGION:-}" ] || [ "$n" -eq 0 ]; then
    np_err "Price_Table is not loaded (scripts/price-table.sh)."
    return 1
  fi
  if [ "$region" = "$PRICE_REGION" ]; then
    NP_PRICE_REGION_WARNING=0
  else
    NP_PRICE_REGION_WARNING=1
  fi
  i=0
  while [ "$i" -lt "$n" ]; do
    printf '%s|%s|%s\n' "${PRICE_NAME[$i]}" "${PRICE_UNIT[$i]}" "${PRICE_USD[$i]}"
    i=$((i + 1))
  done
}

# ---------------------------------------------------------------------------
# np_estimate_cost [HOURS]
# Pure: no AWS calls, no writes. Reads:
#   NP_ENABLED_COMPONENTS  space-separated entries, each one of
#                            name:qty              price from the Price_Table
#                            name:qty:unit_price   overridden price (appears as
#                                                  its own line item value)
#                          name must be a Price_Table component; qty and
#                          unit_price are non-negative decimals.
#                          Example: NP_ENABLED_COMPONENTS="bedrock_nova_lite_input_1k:300 s3_vectors_query_1k:0.1"
#   NP_REGION              Region used for the Price_Table lookup (falls back
#                          to PRICE_REGION with a warning on stderr and
#                          NP_PRICE_REGION_WARNING=1 when it has no rows).
#   HOURS (arg 1)          session length, default 4; positive decimal.
# Prints, one per line:
#   component|unit_price|quantity|line_total      (one per enabled entry)
#   hourly_total|<sum of line totals>
#   session_total|<hourly_total * hours>
# Numbers are printed with 6 decimals. Returns 1 with a message on an unknown
# component, a malformed entry, or invalid hours.
# ---------------------------------------------------------------------------
np_estimate_cost() {
  local hours="${1:-4}" rows entry name qty price rest list=""
  case "$hours" in
    ''|*[!0-9.]*|.|*.*.*)
      np_err "Invalid hours '$hours'."
      return 1
      ;;
  esac
  if ! awk -v h="$hours" 'BEGIN { exit !(h + 0 > 0) }'; then
    np_err "Hours must be greater than zero."
    return 1
  fi

  rows="$(np_price_table_lookup "${NP_REGION:-}")" || return 1
  # The call above ran in a subshell, so repeat the flag computation here.
  if [ "${NP_REGION:-}" = "${PRICE_REGION:-}" ]; then
    NP_PRICE_REGION_WARNING=0
  else
    NP_PRICE_REGION_WARNING=1
    echo "WARNING: no prices for Region '${NP_REGION:-}'; using ${PRICE_REGION} prices." >&2
  fi

  for entry in ${NP_ENABLED_COMPONENTS:-}; do
    name="${entry%%:*}"
    rest="${entry#*:}"
    if [ "$rest" = "$entry" ] || [ -z "$name" ]; then
      np_err "Malformed component '$entry' (expected name:qty or name:qty:unit_price)."
      return 1
    fi
    qty="${rest%%:*}"
    price=""
    case "$rest" in *:*) price="${rest#*:}" ;; esac
    case "$qty" in
      ''|*[!0-9.]*|.|*.*.*) np_err "Invalid quantity in '$entry'."; return 1 ;;
    esac
    if [ -n "$price" ]; then
      case "$price" in
        *[!0-9.]*|.|*.*.*) np_err "Invalid unit price in '$entry'."; return 1 ;;
      esac
    else
      price="$(printf '%s\n' "$rows" | awk -F'|' -v n="$name" '$1 == n { print $3; exit }')"
      if [ -z "$price" ]; then
        np_err "Unknown component '$name' (not in the Price_Table)."
        return 1
      fi
    fi
    list="$list$name|$price|$qty
"
  done

  printf '%s' "$list" | awk -F'|' -v h="$hours" '
    NF == 3 {
      lt = $2 * $3
      printf "%s|%.6f|%s|%.6f\n", $1, $2, $3, lt
      total += lt
    }
    END {
      printf "hourly_total|%.6f\n", total
      printf "session_total|%.6f\n", total * h
    }'
}

# ---------------------------------------------------------------------------
# np_cost_gate ESTIMATE LIMIT OVERRIDE_FLAG
# Returns 0 (apply allowed) iff ESTIMATE <= LIMIT, or ESTIMATE > LIMIT and
# OVERRIDE_FLAG is 1 (--override-cost-limit passed) and np_confirm accepts.
# Returns 1 otherwise, printing the estimate, the limit, and the flag name.
# LIMIT defaults to MAX_SESSION_COST_USD from scripts/budget.conf when empty.
# OVERRIDE_FLAG: 1 = flag passed; anything else (0, empty) = not passed.
# Returns 2 on invalid numeric input.
# ---------------------------------------------------------------------------
np_cost_gate() {
  local estimate="${1:-}" limit="${2:-${MAX_SESSION_COST_USD:-}}" override="${3:-0}"
  local v
  for v in "$estimate" "$limit"; do
    case "$v" in
      ''|*[!0-9.]*|.|*.*.*) np_err "Invalid cost value '$v'."; return 2 ;;
    esac
  done
  if awk -v e="$estimate" -v l="$limit" 'BEGIN { exit !(e + 0 <= l + 0) }'; then
    return 0
  fi
  echo "Estimated session cost \$$estimate exceeds the limit \$$limit (MAX_SESSION_COST_USD in scripts/budget.conf)."
  if [ "$override" != "1" ]; then
    echo "Refusing to continue. Re-run with --override-cost-limit to proceed anyway."
    return 1
  fi
  if np_confirm "Override the session cost limit of \$$limit?"; then
    return 0
  fi
  echo "Override not confirmed. Refusing to continue."
  return 1
}

# ===========================================================================
# Preflight
# ===========================================================================
# Result arrays (parallel, index i describes check i):
#   CHECK_NAME[i]      check name, e.g. "eks"
#   CHECK_REQUIRED[i]  "true" | "false"
#   CHECK_STATUS[i]    "PASS" | "WARN" | "FAIL"
#   CHECK_REASON[i]    short text (last line of the check's output)
#
# Check contract. A check is a command (usually a shell function) run by
# np_check as `"$CMD" "$@"`; there is no eval. Its exit code decides the outcome:
#     0        PASS
#     10       WARN (explicit, regardless of required/optional)
#     other    FAIL if the check is required, WARN if it is optional
# The last line of its combined stdout/stderr becomes the reason.
#
# How tests inject outcomes (pick either):
#   1. Redefine np_aws_call (see scripts/test/stub_aws.sh). The real np_chk_*
#      functions below then run against canned AWS responses.
#   2. Redefine individual np_chk_* functions after sourcing this file, e.g.
#        np_chk_spot() { echo "no spot"; return 1; }
#      np_run_preflight looks the functions up by name when it runs.
#   3. Call np_check directly with your own function, e.g.
#        np_check demo my_fn optional arg1 arg2
# Read results from CHECK_* and NP_PREFLIGHT_PASSED/WARNED/FAILED.

# Optional-check flags. "true" means the optional capability is available.
# NP_FLAG_S3_VECTORS comes from the s3_vectors check. When it is not PASS,
# np_run_preflight sets NP_VECTOR_STORE=opensearch_serverless (written to the
# tfvars as vector_store) and NP_VECTOR_EXTRA_COMPONENTS="opensearch_ocu:2" so
# launch.sh adds the 2 OCU fallback to NP_ENABLED_COMPONENTS (about $0.48/hour).
NP_FLAG_S3_VECTORS="${NP_FLAG_S3_VECTORS:-true}"
NP_VECTOR_STORE="${NP_VECTOR_STORE:-s3_vectors}"
NP_VECTOR_EXTRA_COMPONENTS="${NP_VECTOR_EXTRA_COMPONENTS:-}"

np_checks_reset() {
  CHECK_NAME=()
  CHECK_REQUIRED=()
  CHECK_STATUS=()
  CHECK_REASON=()
  NP_PREFLIGHT_PASSED=0
  NP_PREFLIGHT_WARNED=0
  NP_PREFLIGHT_FAILED=0
}
np_checks_reset

# np_check NAME CMD required|optional [ARGS...]
# Returns 0 for PASS/WARN, 1 for FAIL, 2 for bad usage.
np_check() {
  local name="${1:-}" cmd="${2:-}" class="${3:-}" out rc status reason req idx
  if [ -z "$name" ] || [ -z "$cmd" ]; then
    np_err "np_check: NAME and CMD are required."
    return 2
  fi
  case "$class" in
    required) req="true" ;;
    optional) req="false" ;;
    *) np_err "np_check: third argument must be 'required' or 'optional'."; return 2 ;;
  esac
  shift 3

  out="$("$cmd" "$@" 2>&1)"
  rc=$?
  reason="$(printf '%s\n' "$out" | awk 'NF { last = $0 } END { print last }')"
  reason="$(printf '%s' "$reason" | cut -c1-200)"

  if [ $rc -eq 0 ]; then
    status="PASS"
  elif [ $rc -eq 10 ]; then
    status="WARN"
  elif [ "$req" = "true" ]; then
    status="FAIL"
  else
    status="WARN"
  fi

  idx=${#CHECK_NAME[@]}
  CHECK_NAME[$idx]="$name"
  CHECK_REQUIRED[$idx]="$req"
  CHECK_STATUS[$idx]="$status"
  CHECK_REASON[$idx]="$reason"
  case "$status" in
    PASS) NP_PREFLIGHT_PASSED=$((NP_PREFLIGHT_PASSED + 1)) ;;
    WARN) NP_PREFLIGHT_WARNED=$((NP_PREFLIGHT_WARNED + 1)) ;;
    FAIL) NP_PREFLIGHT_FAILED=$((NP_PREFLIGHT_FAILED + 1)) ;;
  esac

  if [ -n "$reason" ]; then
    printf '%-4s  %s (%s): %s\n' "$status" "$name" "$class" "$reason"
  else
    printf '%-4s  %s (%s)\n' "$status" "$name" "$class"
  fi
  [ "$status" != "FAIL" ]
}

# --- Individual checks (read-only AWS calls through np_aws_call) -----------
np_chk_identity() {
  np_aws_call sts get-caller-identity --query Account --output text || return 1
}

# The freetier API is served from us-east-1 only. Access errors are a WARN
# (exit 10); only a confirmed free plan fails.
np_chk_account_plan() {
  local out plan
  out="$(np_aws_call freetier get-account-plan-state --region us-east-1 --query accountPlanType --output text 2>&1)" || {
    echo "could not read account plan: $out"
    return 10
  }
  plan="$(printf '%s' "$out" | tr '[:lower:]' '[:upper:]' | tr -d '[:space:]')"
  case "$plan" in
    FREE*)
      echo "account plan is $out (free plan); upgrade to a paid plan"
      return 1
      ;;
  esac
  echo "account plan: $out"
}

np_chk_s3() {
  np_aws_call s3api list-buckets --max-items 1 --query 'length(Buckets)' --output text || return 1
}

np_chk_iam() {
  np_aws_call iam list-open-id-connect-providers --query 'length(OpenIDConnectProviderList)' --output text || return 1
}

np_chk_lambda() {
  np_aws_call lambda get-account-settings --region "$NP_REGION" --query 'AccountLimit.ConcurrentExecutions' --output text || return 1
}

# --- Agent-specific checks ---------------------------------------------------
# Bedrock model identifiers. NP_BEDROCK_MODEL_ID mirrors the Terraform variable
# bedrock_model_id (default is the US inference profile for Nova Lite).
NP_BEDROCK_MODEL_ID="${NP_BEDROCK_MODEL_ID:-us.amazon.nova-lite-v1:0}"
NP_BEDROCK_EMBED_MODEL_ID="${NP_BEDROCK_EMBED_MODEL_ID:-amazon.titan-embed-text-v2:0}"

# np_is_not_found TEXT: returns 0 when an AWS error clearly says the thing does
# not exist (as opposed to access denied, throttling, or a network error).
np_is_not_found() {
  case "$1" in
    *ResourceNotFoundException*|*"could not be found"*|*"not found"*|*"is not supported"*|*"Invalid choice"*|*"invalid choice"*) return 0 ;;
    *ValidationException*"identifier"*|*ValidationException*"model"*) return 0 ;;
  esac
  return 1
}

# np_bedrock_foundation_model_status MODEL_ID
# Calls bedrock get-foundation-model. Prints the lifecycle status on success.
# Returns 0 ok, 1 clearly unavailable in the Region, 10 unknown (access or
# transient error).
np_bedrock_foundation_model_status() {
  local out rc
  out="$(np_aws_call bedrock get-foundation-model --region "$NP_REGION" --model-identifier "$1" --query 'modelDetails.modelLifecycle.status' --output text 2>&1)"
  rc=$?
  if [ $rc -ne 0 ]; then
    if np_is_not_found "$out"; then
      echo "foundation model $1 is not available in $NP_REGION"
      return 1
    fi
    echo "could not read foundation model $1: $out"
    return 10
  fi
  case "$out" in
    LEGACY|EOL) echo "foundation model $1 lifecycle status is $out in $NP_REGION"; return 1 ;;
  esac
  echo "$out"
}

# np_chk_bedrock: Bedrock model access for NP_BEDROCK_MODEL_ID.
# CLI verification (AWS CLI 2.38.1 service model, checked locally; the older
# 2.24.20 install has the same bedrock operations): there is NO
# get-foundation-model-availability command. The Bedrock control plane has
# get-foundation-model, list-foundation-models, get-inference-profile and
# list-inference-profiles. Commands used here:
#   - an id with a geo prefix (us., eu., apac., global., us-gov.) is an
#     inference profile: bedrock get-inference-profile, then
#     get-foundation-model on the underlying model id (prefix stripped);
#   - any other id: bedrock get-foundation-model.
# These confirm the model or profile is offered in the Region and not
# LEGACY/EOL. No read-only call can prove that THIS account is entitled to
# invoke the model, so a clean result is reported as WARN (exit 10) with that
# reason, never as a false PASS. Exit 1 only when the model or profile is
# clearly unavailable in the Region.
np_chk_bedrock() {
  local id="$NP_BEDROCK_MODEL_ID" base out rc
  base="$id"
  case "$id" in
    us-gov.*) base="${id#us-gov.}" ;;
    us.*|eu.*|apac.*|global.*) base="${id#*.}" ;;
    arn:*) base="" ;;
  esac
  if [ "$base" != "$id" ]; then
    out="$(np_aws_call bedrock get-inference-profile --region "$NP_REGION" --inference-profile-identifier "$id" --query status --output text 2>&1)"
    rc=$?
    if [ $rc -ne 0 ]; then
      if np_is_not_found "$out"; then
        echo "inference profile $id is not available in $NP_REGION"
        return 1
      fi
      echo "could not read inference profile $id: $out"
      return 10
    fi
    case "$out" in
      ACTIVE) ;;
      *) echo "inference profile $id status is $out"; return 1 ;;
    esac
  fi
  if [ -n "$base" ]; then
    out="$(np_bedrock_foundation_model_status "$base")"
    rc=$?
    if [ $rc -ne 0 ]; then echo "$out"; return $rc; fi
  fi
  echo "$id is offered in $NP_REGION; account entitlement (model access) cannot be verified with read-only calls, confirm in the Bedrock console"
  return 10
}

# np_chk_bedrock_embedding: Titan embedding model used by the knowledge base.
# Same limits as np_chk_bedrock: WARN when offered but entitlement is unknown.
np_chk_bedrock_embedding() {
  local out rc
  out="$(np_bedrock_foundation_model_status "$NP_BEDROCK_EMBED_MODEL_ID")"
  rc=$?
  if [ $rc -ne 0 ]; then echo "$out"; return $rc; fi
  echo "$NP_BEDROCK_EMBED_MODEL_ID is offered in $NP_REGION; account entitlement cannot be verified with read-only calls"
  return 10
}

np_chk_stepfunctions() {
  np_aws_call stepfunctions list-state-machines --region "$NP_REGION" --max-results 1 --query 'length(stateMachines)' --output text || return 1
}

np_chk_dynamodb() {
  np_aws_call dynamodb list-tables --region "$NP_REGION" --max-items 1 --query 'length(TableNames)' --output text || return 1
}

np_chk_sns() {
  np_aws_call sns list-topics --region "$NP_REGION" --query 'length(Topics)' --output text || return 1
}

# Security Hub is queried at runtime (agent/tools/security_hub.py calls
# securityhub get_findings), so it is required. A hub that is not enabled is a
# FAIL; an access error is a WARN because the state is unknown.
np_chk_security_hub() {
  local out rc
  out="$(np_aws_call securityhub describe-hub --region "$NP_REGION" --query HubArn --output text 2>&1)"
  rc=$?
  if [ $rc -eq 0 ]; then echo "$out"; return 0; fi
  case "$out" in
    *InvalidAccessException*|*"not subscribed"*|*ResourceNotFoundException*)
      echo "Security Hub is not enabled in $NP_REGION; the agent's findings tool needs it"
      return 1
      ;;
  esac
  echo "could not read Security Hub state: $out"
  return 10
}

# GuardDuty and IAM Access Analyzer are not called by the agent code or its
# Lambda IAM policy (only securityhub:GetFindings and friends), so they are
# optional. Not enabled returns 1, which np_check turns into WARN.
np_chk_guardduty() {
  local out
  out="$(np_aws_call guardduty list-detectors --region "$NP_REGION" --query 'length(DetectorIds)' --output text 2>&1)" || { echo "could not list detectors: $out"; return 1; }
  if [ "$out" = "0" ]; then echo "GuardDuty has no detector in $NP_REGION"; return 1; fi
  echo "$out detector(s)"
}

np_chk_access_analyzer() {
  local out
  out="$(np_aws_call accessanalyzer list-analyzers --region "$NP_REGION" --query 'length(analyzers)' --output text 2>&1)" || { echo "could not list analyzers: $out"; return 1; }
  if [ "$out" = "0" ]; then echo "no IAM Access Analyzer in $NP_REGION"; return 1; fi
  echo "$out analyzer(s)"
}

# S3 Vectors (optional). The aws CLI 2.38.1 service model has the s3vectors
# service with ListVectorBuckets (checked locally); older CLIs lack it and the
# call fails, which is treated as unavailable.
np_chk_s3_vectors() {
  local out
  out="$(np_aws_call s3vectors list-vector-buckets --region "$NP_REGION" --max-results 1 --query 'length(vectorBuckets)' --output text 2>&1)" || { echo "S3 Vectors unavailable: $out"; return 1; }
  echo "S3 Vectors available"
}

# np_run_preflight
# Resets results and flags, runs the read-only checks, prints the summary, and
# sets NP_FLAG_* to false for each optional check that is not PASS. Returns 1
# only if a required check failed.
#
# Check names (the CHECK_NAME values):
#   required: identity, account_plan, s3, iam, lambda, stepfunctions, dynamodb,
#             sns, bedrock, bedrock_embedding, security_hub
#   optional: guardduty, access_analyzer, s3_vectors
# bedrock and bedrock_embedding report WARN (exit 10) when the model is offered
# in the Region, because read-only calls cannot prove account entitlement; they
# FAIL only when the model or profile is clearly unavailable.
# The EKS-specific checks (EKS, EC2, Spot, ECR, RDS, Managed Grafana,
# vCPU/VPC/EIP quotas) do not apply to the agent.
np_run_preflight() {
  np_checks_reset
  NP_FLAG_S3_VECTORS="true"
  NP_VECTOR_STORE="s3_vectors"
  NP_VECTOR_EXTRA_COMPONENTS=""

  np_check identity          np_chk_identity          required
  np_check account_plan      np_chk_account_plan      required
  np_check s3                np_chk_s3                required
  np_check iam               np_chk_iam               required
  np_check lambda            np_chk_lambda            required
  np_check stepfunctions     np_chk_stepfunctions     required
  np_check dynamodb          np_chk_dynamodb          required
  np_check sns               np_chk_sns               required
  np_check bedrock           np_chk_bedrock           required
  np_check bedrock_embedding np_chk_bedrock_embedding required
  np_check security_hub      np_chk_security_hub      required
  np_check guardduty         np_chk_guardduty         optional
  np_check access_analyzer   np_chk_access_analyzer   optional
  np_check s3_vectors        np_chk_s3_vectors        optional

  local i n=${#CHECK_NAME[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    if [ "${CHECK_REQUIRED[$i]}" = "false" ] && [ "${CHECK_STATUS[$i]}" != "PASS" ]; then
      case "${CHECK_NAME[$i]}" in
        s3_vectors)
          NP_FLAG_S3_VECTORS="false"
          NP_VECTOR_STORE="opensearch_serverless"
          NP_VECTOR_EXTRA_COMPONENTS="opensearch_ocu:2"
          echo "WARNING: S3 Vectors is not available. The knowledge base falls back to OpenSearch Serverless,"
          echo "WARNING: which bills about \$0.48/hour (2 OCU) while it exists. The cost estimate MUST include"
          echo "WARNING: opensearch_ocu:2 (NP_VECTOR_EXTRA_COMPONENTS). Teardown after use."
          ;;
      esac
    fi
    i=$((i + 1))
  done
  export NP_FLAG_S3_VECTORS NP_VECTOR_STORE NP_VECTOR_EXTRA_COMPONENTS

  echo "$NP_PREFLIGHT_PASSED passed, $NP_PREFLIGHT_WARNED warned, $NP_PREFLIGHT_FAILED failed"
  [ "$NP_PREFLIGHT_FAILED" -eq 0 ]
}

# ---------------------------------------------------------------------------
# np_write_tfvars
# Writes $NP_REPO_ROOT/terraform/environments/dev/launch.auto.tfvars.
#   vector_store = "s3_vectors" when NP_FLAG_S3_VECTORS=true, otherwise
#                  "opensearch_serverless" (the optional, hourly-billed
#                  fallback, chosen when preflight found S3 Vectors unavailable).
# The variable itself is added to the Environment_Stack by task 10.5.
# NP_TF_ENV_DIR overrides the directory. Output is deterministic.
# ---------------------------------------------------------------------------
np_write_tfvars() {
  local dir="${NP_TF_ENV_DIR:-$NP_REPO_ROOT/terraform/environments/dev}"
  local vec="${NP_FLAG_S3_VECTORS:-true}" store tmp
  case "$vec" in true|false) ;; *) np_err "NP_FLAG_S3_VECTORS must be true or false (got '$vec')."; return 1 ;; esac
  if [ "$vec" = "true" ]; then store="s3_vectors"; else store="opensearch_serverless"; fi
  mkdir -p "$dir" || return 1
  tmp="$dir/.launch.auto.tfvars.tmp.$$"
  {
    echo "# Generated by launch.sh from preflight results. Do NOT commit."
    echo "vector_store = \"$store\""
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$dir/launch.auto.tfvars"
}

# ---------------------------------------------------------------------------
# np_require_terraform_backend [ACCOUNT_ID] [REGION]
# Renders backend.hcl in the Environment_Stack directory. Defaults to
# NP_ACCOUNT_ID / NP_REGION. The state key lives in main.tf's backend block, so
# the file holds only bucket and region. Same inputs give byte-identical output.
# NP_STATE_BUCKET_PREFIX defaults to northpay-agent-tfstate (bootstrap names the
# bucket "<project>-tfstate-<account>").
# ---------------------------------------------------------------------------
np_state_bucket_name() {
  printf '%s-%s' "${NP_STATE_BUCKET_PREFIX:-northpay-agent-tfstate}" "$1"
}

np_require_terraform_backend() {
  local account="${1:-${NP_ACCOUNT_ID:-}}" region="${2:-${NP_REGION:-}}"
  local dir="${NP_TF_ENV_DIR:-$NP_REPO_ROOT/terraform/environments/dev}" tmp
  case "$account" in ''|*[!0-9]*) np_err "Invalid account ID '$account' for backend.hcl."; return 1 ;; esac
  case "$region" in
    ''|*[!a-z0-9-]*) np_err "Invalid Region '$region' for backend.hcl."; return 1 ;;
  esac
  mkdir -p "$dir" || return 1
  tmp="$dir/.backend.hcl.tmp.$$"
  {
    echo "# Generated by launch.sh from bootstrap/terraform output."
    echo "# Do NOT commit — it's in .gitignore."
    echo "bucket = \"$(np_state_bucket_name "$account")\""
    echo "region = \"$region\""
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$dir/backend.hcl"
}

# ---------------------------------------------------------------------------
# np_detect_bootstrap_state
# Read-only. Looks for Bootstrap_Stack resources that already exist in the
# account and sets (also exported):
#   NP_CREATE_OIDC_PROVIDER  true|false   GitHub OIDC provider (create_oidc_provider)
#   NP_CREATE_BUDGET         true|false   Budget named $NP_BUDGET_NAME (create_budget)
#   NP_CREATE_STATE_BUCKET   true|false   state bucket
#   NP_CREATE_ECR_REPOS      space-separated repository names that are missing
# Existing resources map to false/skip. An unexpected error (not a clear
# "not found") returns 1 without guessing. Uses NP_ACCOUNT_ID, NP_REGION and
# NP_ECR_REPOS (default empty: the agent bootstrap has no repositories by default).
# Caution for callers: if Terraform already manages these resources in the
# bootstrap state, set create_* to true instead (or skip detection), because
# false would plan their destruction.
# ---------------------------------------------------------------------------
NP_BUDGET_NAME="${NP_BUDGET_NAME:-northpay-free-plan-credit}"

np_detect_bootstrap_state() {
  local out rc repo bucket missing=""
  NP_CREATE_OIDC_PROVIDER="true"
  NP_CREATE_BUDGET="true"
  NP_CREATE_STATE_BUCKET="true"
  NP_CREATE_ECR_REPOS=""

  out="$(np_aws_call iam list-open-id-connect-providers --query 'OpenIDConnectProviderList[].Arn' --output text 2>&1)"
  rc=$?
  if [ $rc -ne 0 ]; then np_err "Could not list OIDC providers: $out"; return 1; fi
  case "$out" in *token.actions.githubusercontent.com*) NP_CREATE_OIDC_PROVIDER="false" ;; esac

  # The Budgets API is served from us-east-1.
  out="$(np_aws_call budgets describe-budgets --account-id "${NP_ACCOUNT_ID:-}" --region us-east-1 --query 'Budgets[].BudgetName' --output text 2>&1)"
  rc=$?
  if [ $rc -ne 0 ]; then
    case "$out" in
      *NotFoundException*) ;;
      *) np_err "Could not list budgets: $out"; return 1 ;;
    esac
  else
    case " $(printf '%s' "$out" | tr '\t' ' ') " in *" $NP_BUDGET_NAME "*) NP_CREATE_BUDGET="false" ;; esac
  fi

  bucket="$(np_state_bucket_name "${NP_ACCOUNT_ID:-}")"
  out="$(np_aws_call s3api head-bucket --bucket "$bucket" 2>&1)"
  rc=$?
  if [ $rc -eq 0 ]; then
    NP_CREATE_STATE_BUCKET="false"
  else
    case "$out" in
      *404*|*NoSuchBucket*|*"Not Found"*) ;;
      *) np_err "Could not check state bucket $bucket: $out"; return 1 ;;
    esac
  fi

  for repo in $NP_ECR_REPOS; do
    out="$(np_aws_call ecr describe-repositories --region "$NP_REGION" --repository-names "$repo" --query 'repositories[].repositoryName' --output text 2>&1)"
    rc=$?
    if [ $rc -ne 0 ]; then
      case "$out" in
        *RepositoryNotFoundException*) missing="$missing${missing:+ }$repo" ;;
        *) np_err "Could not check ECR repository $repo: $out"; return 1 ;;
      esac
    fi
  done
  NP_CREATE_ECR_REPOS="$missing"

  export NP_CREATE_OIDC_PROVIDER NP_CREATE_BUDGET NP_CREATE_STATE_BUCKET NP_CREATE_ECR_REPOS
  return 0
}

# ---------------------------------------------------------------------------
# np_session_age_warning START_TS NOW_TS [THRESHOLD_HOURS]
# START_TS and NOW_TS are epoch seconds. Prints the still-billing warning iff
# (NOW_TS - START_TS) / 3600 >= THRESHOLD_HOURS (default 8). Returns 0 either
# way, 2 on invalid input.
# ---------------------------------------------------------------------------
np_session_age_warning() {
  local start="${1:-}" now="${2:-}" thr="${3:-8}" v
  for v in "$start" "$now"; do
    case "$v" in ''|*[!0-9]*) np_err "Invalid timestamp '$v'."; return 2 ;; esac
  done
  case "$thr" in ''|*[!0-9.]*|.|*.*.*) np_err "Invalid threshold '$thr'."; return 2 ;; esac
  if awk -v s="$start" -v n="$now" -v t="$thr" 'BEGIN { exit !((n - s) >= t * 3600) }'; then
    awk -v s="$start" -v n="$now" 'BEGIN { printf "WARNING: this session has been running for %.1f hours and is still billing. Run teardown.sh when you are done.\n", (n - s) / 3600 }'
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Cross-repo session warning (Requirement 11.4)
# ---------------------------------------------------------------------------
# The agent and northpay-eks-platform can both be launched in one account and
# Region. This repo must stay standalone, so it cannot read the EKS
# price table. Instead it uses a documented constant for the EKS session's
# hourly cost:
#   NP_SIBLING_HOURLY_DEFAULT_USD = 0.2807
# That is the default session estimate in the EKS README: EKS control plane,
# 2 m6g.large nodes, a t4g.nano NAT instance and 1 ALB. Override it with the
# NP_SIBLING_HOURLY_DEFAULT_USD environment variable when the EKS prices change.
#   NP_SIBLING_PROJECT_TAG  Project tag value of the sibling (default
#                           northpay-eks-platform).
NP_SIBLING_PROJECT_TAG="${NP_SIBLING_PROJECT_TAG:-northpay-eks-platform}"
NP_SIBLING_HOURLY_DEFAULT_USD="${NP_SIBLING_HOURLY_DEFAULT_USD:-0.2807}"
# Outputs of np_detect_sibling_session (plain shell variables; call the
# function directly, not inside $( ), to read them):
NP_SIBLING_ACTIVE="${NP_SIBLING_ACTIVE:-0}"      # 1 | 0 | unknown
NP_SIBLING_HOURLY_USD="${NP_SIBLING_HOURLY_USD:-0}"

# np_detect_sibling_session
# Read-only (np_aws_call only). Looks, in NP_REGION, for:
#   1. resources of type eks:cluster tagged Project=$NP_SIBLING_PROJECT_TAG
#      (resourcegroupstaggingapi get-resources);
#   2. fallback when that finds none: running EC2 instances with the same tag.
# Sets NP_SIBLING_ACTIVE to 1 (found), 0 (checked, none) or unknown (a query
# failed and nothing was found). When active, NP_SIBLING_HOURLY_USD is the
# NP_SIBLING_HOURLY_DEFAULT_USD estimate, otherwise 0. A query error prints a
# WARN line and never fails: the function always returns 0 so a launch is not
# blocked by it.
np_detect_sibling_session() {
  local tag="$NP_SIBLING_PROJECT_TAG" err_note="" out rc count="" ec2_failed=0 tag_failed=0 hourly
  NP_SIBLING_ACTIVE="0"
  NP_SIBLING_HOURLY_USD="0"

  hourly="$NP_SIBLING_HOURLY_DEFAULT_USD"
  case "$hourly" in
    ''|*[!0-9.]*|.|*.*.*)
      echo "WARN  sibling session: invalid NP_SIBLING_HOURLY_DEFAULT_USD '$hourly'; using 0.2807"
      hourly="0.2807"
      ;;
  esac

  out="$(np_aws_call resourcegroupstaggingapi get-resources ${NP_REGION:+--region "$NP_REGION"} \
    --tag-filters "Key=Project,Values=$tag" --resource-type-filters eks:cluster \
    --query 'length(ResourceTagMappingList)' --output text 2>&1)"
  rc=$?
  if [ $rc -eq 0 ]; then
    case "$out" in ''|*[!0-9]*) tag_failed=1 ;; *) count="$out" ;; esac
  else
    tag_failed=1
  fi
  [ "$tag_failed" -eq 1 ] && err_note="tagging: $(printf '%s' "$out" | tail -n 1 | cut -c1-160)"

  if [ -z "$count" ] || [ "$count" = "0" ]; then
    out="$(np_aws_call ec2 describe-instances ${NP_REGION:+--region "$NP_REGION"} \
      --filters "Name=tag:Project,Values=$tag" "Name=instance-state-name,Values=running" \
      --query 'length(Reservations[].Instances[])' --output text 2>&1)"
    rc=$?
    if [ $rc -eq 0 ]; then
      case "$out" in
        ''|*[!0-9]*) ec2_failed=1 ;;
        *) if [ "$out" != "0" ]; then count="$out"; fi ;;
      esac
    else
      ec2_failed=1
    fi
    if [ "$ec2_failed" -eq 1 ]; then
      err_note="${err_note:+$err_note; }ec2: $(printf '%s' "$out" | tail -n 1 | cut -c1-160)"
    fi
  fi

  if [ -n "$count" ] && [ "$count" != "0" ]; then
    NP_SIBLING_ACTIVE="1"
    NP_SIBLING_HOURLY_USD="$hourly"
  elif [ "$tag_failed" -eq 1 ] || [ "$ec2_failed" -eq 1 ]; then
    NP_SIBLING_ACTIVE="unknown"
    echo "WARN  could not check for a $tag session (${err_note}); continuing"
  fi
  export NP_SIBLING_ACTIVE NP_SIBLING_HOURLY_USD
  return 0
}

# np_print_combined_cost AGENT_HOURLY
# Uses NP_SIBLING_* from np_detect_sibling_session. Prints nothing when the
# sibling is not active. When active, prints a warning with the agent, sibling
# and combined hourly cost (USD, 4 decimals). When unknown, prints a note that
# the combined cost could not be confirmed. Returns 2 on invalid input.
np_print_combined_cost() {
  local agent="${1:-}"
  case "$agent" in
    ''|*[!0-9.]*|.|*.*.*) np_err "Invalid hourly cost '$agent'."; return 2 ;;
  esac
  case "${NP_SIBLING_ACTIVE:-0}" in
    1)
      awk -v a="$agent" -v s="${NP_SIBLING_HOURLY_USD:-0}" -v t="$NP_SIBLING_PROJECT_TAG" 'BEGIN {
        printf "WARNING: a %s session is already active in this account and Region.\n", t
        printf "  Agent session:    $%.4f/hour\n", a
        printf "  %s (estimate): $%.4f/hour\n", t, s
        printf "  Combined:         $%.4f/hour\n", a + s
      }'
      ;;
    unknown)
      echo "NOTE: could not confirm whether a $NP_SIBLING_PROJECT_TAG session is active; the combined cost may be higher than the agent estimate alone."
      ;;
  esac
  return 0
}

# ===========================================================================
# Teardown
# ===========================================================================
# Mutating operations go through these wrappers so tests can stub them:
#   np_aws_call              (aws CLI, shared with the rest of this file)
#   np_tf_destroy DIR        (terraform destroy of the Environment_Stack)
#   np_tf_destroy_bootstrap  (Bootstrap_Stack: apply force_destroy_state=true, then destroy)
# Read-only helper that tests may also stub:
#   np_tf_state_list DIR     (prints one address per line; empty means no state)
#   np_tf_bootstrap_state_list  (same for the Bootstrap_Stack; empty means already destroyed,
#                             which makes --all skip the bootstrap step: Requirement 5.10)
#
# Agent-specific ensure-gone cleanup that runs BEFORE terraform destroy:
#   1. Stop RUNNING Step Functions executions of the project's state machines
#      (found through the Project tag), then wait until none are running.
#   2. Empty the runbooks S3 bucket (all object versions and delete markers).
#      The bucket is versioned and has no force_destroy in Terraform, so a
#      non-empty bucket makes terraform destroy fail.
# Both steps are safe to repeat: with nothing to stop or delete they change
# nothing. In --dry-run they print one planned action per real action and make
# no mutating call. Lambda functions, DynamoDB tables, Bedrock guardrails and
# the knowledge base are plain Terraform resources and need no pre-cleanup. S3
# Vectors buckets and indexes are not created by Terraform at the moment; if
# task 10.5 adds them, add an ensure-gone step here (indexes must be deleted
# before the vector bucket).
#
# Tunables (environment variables; tests set the waits to 0):
#   NP_TEARDOWN_TIMEOUT_SECONDS  max wait per cleanup step      (default 900)
#   NP_TEARDOWN_POLL_SECONDS     pause between checks           (default 15)
#   NP_PROJECT_TAG       value of the Project tag the Environment_Stack applies
#                        through provider default_tags in
#                        terraform/environments/dev/main.tf     (default northpay-cloudops-agent)
#   NP_ENVIRONMENT       Terraform "environment" variable value (default dev)
#   NP_RUNBOOKS_BUCKET   runbooks bucket name; default
#                        northpay-cloudops-runbooks-<environment>-<account>
#                        as in terraform/modules/knowledge-base/main.tf
#   NP_S3VECTORS_PREFIX  name prefix used to find S3 Vectors buckets in the
#                        leftover report                         (default northpay-cloudops)
#   NP_ECR_REPOS         persistent ECR repositories, space separated. Empty by
#                        default: the agent bootstrap ecr_repositories default is [].
#   NP_ENV_TF_ARGS       extra terraform args for the Environment_Stack destroy
#                        (notification_email is a required variable with no
#                        default, for example "-var notification_email=a@b.co")
#   NP_BOOTSTRAP_TF_ARGS extra terraform args for bootstrap/ (required variables
#                        project, github_repo, state_key_prefix have no defaults,
#                        for example "-var-file=terraform.tfvars")
#
# Bootstrap destroy and force_destroy_state: the state bucket is versioned, so
# terraform cannot delete it while it holds objects unless the bucket resource
# has force_destroy = true in state. Changing that attribute needs an apply
# first, so np_tf_destroy_bootstrap runs
#   terraform apply -target=aws_s3_bucket.state -var force_destroy_state=true
# and only then terraform destroy -var force_destroy_state=true. This happens
# only on the --all path, never for a plain teardown.

NP_TEARDOWN_TIMEOUT_SECONDS="${NP_TEARDOWN_TIMEOUT_SECONDS:-900}"
NP_TEARDOWN_POLL_SECONDS="${NP_TEARDOWN_POLL_SECONDS:-15}"
NP_PROJECT_TAG="${NP_PROJECT_TAG:-northpay-cloudops-agent}"
NP_ENVIRONMENT="${NP_ENVIRONMENT:-dev}"
NP_ECR_REPOS="${NP_ECR_REPOS-}"

np_td_env_dir() {
  printf '%s' "${NP_TF_ENV_DIR:-$NP_REPO_ROOT/terraform/environments/dev}"
}

np_td_runbooks_bucket() {
  printf '%s' "${NP_RUNBOOKS_BUCKET:-northpay-cloudops-runbooks-$NP_ENVIRONMENT-${NP_ACCOUNT_ID:-}}"
}

if ! type np_tf_state_list >/dev/null 2>&1; then
  np_tf_state_list() {
    local dir="${1:-$(np_td_env_dir)}"
    # No backend.hcl means the stack was never initialised here (or --all removed it).
    [ -f "$dir/backend.hcl" ] || return 0
    terraform -chdir="$dir" init -input=false -reconfigure -backend-config=backend.hcl >/dev/null || return 1
    terraform -chdir="$dir" state list
  }
fi

if ! type np_tf_bootstrap_state_list >/dev/null 2>&1; then
  np_tf_bootstrap_state_list() {
    local dir="${NP_BOOTSTRAP_DIR:-$NP_REPO_ROOT/bootstrap}"
    # The bootstrap uses local state. No state file means nothing was ever created here.
    [ -f "$dir/terraform.tfstate" ] || return 0
    terraform -chdir="$dir" state list
  }
fi
if ! type np_tf_destroy >/dev/null 2>&1; then
  np_tf_destroy() {
    local dir="${1:-$(np_td_env_dir)}"
    terraform -chdir="$dir" init -input=false -reconfigure -backend-config=backend.hcl >/dev/null || return 1
    # NP_ENV_TF_ARGS carries required variables (notification_email has no default).
    # shellcheck disable=SC2086
    terraform -chdir="$dir" destroy -input=false -auto-approve ${NP_ENV_TF_ARGS:-}
  }
fi

if ! type np_tf_destroy_bootstrap >/dev/null 2>&1; then
  np_tf_destroy_bootstrap() {
    local dir="${NP_BOOTSTRAP_DIR:-$NP_REPO_ROOT/bootstrap}"
    # shellcheck disable=SC2086
    terraform -chdir="$dir" apply -input=false -auto-approve -target=aws_s3_bucket.state \
      -var force_destroy_state=true ${NP_BOOTSTRAP_TF_ARGS:-} || return 1
    # shellcheck disable=SC2086
    terraform -chdir="$dir" destroy -input=false -auto-approve \
      -var force_destroy_state=true ${NP_BOOTSTRAP_TF_ARGS:-}
  }
fi

# ---------------------------------------------------------------------------
# np_teardown_select_resources [--all]
# Prints the destroy/delete set, one "kind|identifier" line each.
# Session resources always: env|<Environment_Stack dir>, plus the cleanup
# targets sfn-executions and runbooks-bucket.
# Persistent_Resources (state bucket, ECR repositories) and the Bootstrap_Stack
# appear only with --all.
# ---------------------------------------------------------------------------
np_teardown_select_resources() {
  local all="false" repo
  while [ $# -gt 0 ]; do
    case "$1" in
      --all) all="true" ;;
    esac
    shift
  done
  echo "cleanup|sfn-executions"
  echo "cleanup|runbooks-bucket"
  echo "env|$(np_td_env_dir)"
  if [ "$all" = "true" ]; then
    echo "bootstrap|${NP_BOOTSTRAP_DIR:-$NP_REPO_ROOT/bootstrap}"
    echo "state-bucket|$(np_state_bucket_name "${NP_ACCOUNT_ID:-}")"
    for repo in $NP_ECR_REPOS; do
      echo "ecr-repository|$repo"
    done
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Listing helpers. Each prints one identifier per line and returns non-zero on
# an unexpected error, so a failed query is never read as "gone".
# ---------------------------------------------------------------------------

# np_td_tagged_arns RESOURCE_TYPE [TAG_KEY [TAG_VALUE]]
# Uses the Resource Groups Tagging API. Default filter: Project=$NP_PROJECT_TAG.
np_td_tagged_arns() {
  local rtype="$1" key="${2:-Project}" val="${3-$NP_PROJECT_TAG}" out rc
  if [ -n "$val" ]; then
    out="$(np_aws_call resourcegroupstaggingapi get-resources --region "$NP_REGION" \
      --resource-type-filters "$rtype" --tag-filters "Key=$key,Values=$val" \
      --query 'ResourceTagMappingList[].ResourceARN' --output text 2>&1)"
  else
    out="$(np_aws_call resourcegroupstaggingapi get-resources --region "$NP_REGION" \
      --resource-type-filters "$rtype" --tag-filters "Key=$key" \
      --query 'ResourceTagMappingList[].ResourceARN' --output text 2>&1)"
  fi
  rc=$?
  if [ $rc -ne 0 ]; then
    np_err "tag query for $rtype failed: $out"
    return 1
  fi
  printf '%s\n' "$out" | tr '\t' '\n' | awk 'NF && $0 != "None"'
}

# State machines of the project (ARNs).
np_td_list_state_machines() {
  np_td_tagged_arns states:stateMachine
}

# RUNNING executions across the project's state machines (execution ARNs).
np_td_list_running_executions() {
  local machines sm out rc all=""
  machines="$(np_td_list_state_machines)" || return 1
  [ -n "$machines" ] || return 0
  while IFS= read -r sm; do
    [ -n "$sm" ] || continue
    out="$(np_aws_call stepfunctions list-executions --region "$NP_REGION" \
      --state-machine-arn "$sm" --status-filter RUNNING \
      --query 'executions[].executionArn' --output text 2>&1)"
    rc=$?
    if [ $rc -ne 0 ]; then
      case "$out" in
        *StateMachineDoesNotExist*) continue ;;
      esac
      np_err "list-executions failed for $sm: $out"
      return 1
    fi
    all="$all
$(printf '%s\n' "$out" | tr '\t' '\n' | awk 'NF && $0 != "None"')"
  done <<EOF
$machines
EOF
  printf '%s\n' "$all" | awk 'NF'
}

# np_td_bucket_batch BUCKET KIND
# Prints a delete-objects payload ({"Objects":[...]}) for up to 500 object
# versions (KIND=Versions) or delete markers (KIND=DeleteMarkers), or nothing
# when there are none. Returns 2 when the bucket does not exist, 1 on any
# other error.
np_td_bucket_batch() {
  local bucket="$1" kind="$2" out rc
  out="$(np_aws_call s3api list-object-versions --region "$NP_REGION" --bucket "$bucket" \
    --max-items 500 --query "{Objects: $kind[].{Key: Key, VersionId: VersionId}}" --output json 2>&1)"
  rc=$?
  if [ $rc -ne 0 ]; then
    case "$out" in
      *NoSuchBucket*|*"Not Found"*|*404*) return 2 ;;
    esac
    np_err "list-object-versions on $bucket failed: $out"
    return 1
  fi
  case "$out" in
    *'"Key"'*) printf '%s' "$out" ;;
  esac
  return 0
}

# Predicate for np_td_wait: return 0 only when the list was read successfully and is empty.
np_td_executions_gone() { local o; o="$(np_td_list_running_executions)" || return 1; [ -z "$o" ]; }

# ---------------------------------------------------------------------------
# np_td_wait DESCRIPTION CMD [ARGS...]
# Polls CMD until it returns 0. Gives up after NP_TEARDOWN_TIMEOUT_SECONDS
# (0 means one check, no waiting). Returns 1 on timeout.
# ---------------------------------------------------------------------------
np_td_wait() {
  local desc="$1" elapsed=0 step
  shift
  while :; do
    if "$@"; then return 0; fi
    if [ "$elapsed" -ge "${NP_TEARDOWN_TIMEOUT_SECONDS:-0}" ]; then
      np_err "Timed out waiting for: $desc"
      return 1
    fi
    sleep "${NP_TEARDOWN_POLL_SECONDS:-0}"
    step="${NP_TEARDOWN_POLL_SECONDS:-0}"
    [ "$step" -le 0 ] && step=1
    elapsed=$((elapsed + step))
  done
}

# np_td_stop_executions MODE LIST
# For each execution ARN in LIST: print the plan (dry-run) or stop it.
# Stopping an execution that already finished is not an error. Returns 1 if
# any stop failed.
np_td_stop_executions() {
  local dry="$1" list="$2" arn out rc=0 erc
  [ -n "$list" ] || return 0
  while IFS= read -r arn; do
    [ -n "$arn" ] || continue
    if [ "$dry" = "true" ]; then
      echo "[dry-run] would stop Step Functions execution $arn"
    else
      echo "Stopping Step Functions execution $arn"
      out="$(np_aws_call stepfunctions stop-execution --region "$NP_REGION" \
        --execution-arn "$arn" --cause "northpay teardown" 2>&1)"
      erc=$?
      if [ $erc -ne 0 ]; then
        case "$out" in
          *ExecutionDoesNotExist*) ;;
          *) np_err "stop-execution failed for $arn: $out"; rc=1 ;;
        esac
      fi
    fi
  done <<EOF
$list
EOF
  return $rc
}

# np_td_empty_runbooks_bucket MODE
# Deletes every object version and delete marker in the runbooks bucket, in
# batches of up to 500, so terraform can remove the bucket. A missing bucket
# counts as done. In dry-run only reads. Returns 1 on failure.
np_td_empty_runbooks_bucket() {
  local dry="$1" bucket kind payload rc derr guard
  bucket="$(np_td_runbooks_bucket)"
  case "$bucket" in
    *-) np_info "Runbooks bucket name is incomplete (no account ID); skipping bucket cleanup."; return 0 ;;
  esac
  for kind in Versions DeleteMarkers; do
    guard=0
    while [ "$guard" -lt 1000 ]; do
      guard=$((guard + 1))
      payload="$(np_td_bucket_batch "$bucket" "$kind")"
      rc=$?
      [ $rc -eq 2 ] && return 0
      [ $rc -eq 0 ] || return 1
      [ -n "$payload" ] || break
      if [ "$dry" = "true" ]; then
        echo "[dry-run] would delete all object versions and delete markers in s3://$bucket"
        return 0
      fi
      echo "Deleting a batch of $kind from s3://$bucket"
      derr="$(np_aws_call s3api delete-objects --region "$NP_REGION" --bucket "$bucket" \
        --delete "$payload" --query 'Errors[].Key' --output text 2>&1)" || {
        np_err "delete-objects on $bucket failed: $derr"
        return 1
      }
      case "$derr" in
        ''|None) ;;
        *) np_err "delete-objects on $bucket reported errors for: $derr"; return 1 ;;
      esac
    done
  done
  return 0
}

# ---------------------------------------------------------------------------
# np_leftover_report
# Read-only. Looks for resources that would still bill or block a clean
# account. Fills the parallel arrays
#   LEFTOVER_TYPE[] LEFTOVER_ID[] LEFTOVER_SUGGESTION[]
# prints one block per entry, and returns 0 when empty or 1 when not.
# Categories (Requirement 5.7 list, kept in full because the queries are
# cheap): EC2 instances, NAT gateways, Elastic IPs, load balancers, EBS
# volumes, EKS clusters, RDS clusters, OpenSearch Serverless collections and
# CloudWatch log groups, all by Project=$NP_PROJECT_TAG. Agent additions:
# Lambda functions, Step Functions state machines, DynamoDB tables, S3
# buckets, Bedrock knowledge bases (all by the same tag) and S3 Vectors
# buckets (no tag query; matched by name prefix $NP_S3VECTORS_PREFIX).
# A category whose query fails is reported as type query_failed (the report
# cannot claim the account is clean), so the result is non-zero too.
# ---------------------------------------------------------------------------
np_leftover_add() {
  local idx=${#LEFTOVER_TYPE[@]}
  LEFTOVER_TYPE[$idx]="$1"
  LEFTOVER_ID[$idx]="$2"
  LEFTOVER_SUGGESTION[$idx]="$3"
}

# np_leftover_scan TYPE IDS SUGGESTION_TEMPLATE  (template uses %ID%)
np_leftover_scan() {
  local type="$1" ids="$2" tmpl="$3" id sug
  [ -n "$ids" ] || return 0
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    sug="${tmpl//%ID%/$id}"
    np_leftover_add "$type" "$id" "$sug"
  done <<EOF
$ids
EOF
}

# np_leftover_describe TYPE SUGGESTION_TEMPLATE AWS_ARGS...  (output: text ids)
np_leftover_describe() {
  local type="$1" tmpl="$2" out rc
  shift 2
  out="$(np_aws_call "$@" 2>&1)"
  rc=$?
  if [ $rc -ne 0 ]; then
    np_leftover_add "query_failed" "$type" "Re-run teardown.sh after fixing: $(printf '%s' "$out" | head -n 1 | cut -c1-160)"
    return 0
  fi
  np_leftover_scan "$type" "$(printf '%s\n' "$out" | tr '\t' '\n' | awk 'NF && $0 != "None"')" "$tmpl"
}

# np_leftover_tagged TYPE RESOURCE_TYPE SUGGESTION_TEMPLATE [arn|logname|lastseg|lastcolon]
# Modes shorten the ARN to the identifier the delete command needs:
#   logname    arn:aws:logs:R:A:log-group:NAME[:*]  -> NAME
#   lastseg    text after the last "/"              (dynamodb table, knowledge base)
#   lastcolon  text after the last ":"              (lambda function, s3 bucket)
np_leftover_tagged() {
  local type="$1" rtype="$2" tmpl="$3" mode="${4:-arn}" arns
  if ! arns="$(np_td_tagged_arns "$rtype" 2>/dev/null)"; then
    np_leftover_add "query_failed" "$type" "Re-run teardown.sh after fixing access to the Resource Groups Tagging API"
    return 0
  fi
  case "$mode" in
    logname)
      arns="$(printf '%s\n' "$arns" | awk 'NF { sub(/^.*:log-group:/, ""); sub(/:\*$/, ""); print }')" ;;
    lastseg)
      arns="$(printf '%s\n' "$arns" | awk 'NF { sub(/^.*\//, ""); print }')" ;;
    lastcolon)
      arns="$(printf '%s\n' "$arns" | awk 'NF { sub(/^.*:/, ""); print }')" ;;
  esac
  np_leftover_scan "$type" "$arns" "$tmpl"
}

np_leftover_report() {
  local p="$NP_PROJECT_TAG" r="$NP_REGION" i n
  LEFTOVER_TYPE=()
  LEFTOVER_ID=()
  LEFTOVER_SUGGESTION=()

  np_leftover_describe ec2_instance \
    "aws ec2 terminate-instances --region $r --instance-ids %ID%" \
    ec2 describe-instances --region "$r" \
    --filters "Name=tag:Project,Values=$p" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text
  np_leftover_describe nat_gateway \
    "aws ec2 delete-nat-gateway --region $r --nat-gateway-id %ID%" \
    ec2 describe-nat-gateways --region "$r" \
    --filter "Name=tag:Project,Values=$p" "Name=state,Values=pending,available" \
    --query 'NatGateways[].NatGatewayId' --output text
  np_leftover_describe elastic_ip \
    "aws ec2 release-address --region $r --allocation-id %ID%" \
    ec2 describe-addresses --region "$r" \
    --filters "Name=tag:Project,Values=$p" \
    --query 'Addresses[].AllocationId' --output text
  np_leftover_tagged load_balancer elasticloadbalancing:loadbalancer \
    "aws elbv2 delete-load-balancer --region $r --load-balancer-arn %ID%"
  np_leftover_describe ebs_volume \
    "aws ec2 delete-volume --region $r --volume-id %ID%" \
    ec2 describe-volumes --region "$r" \
    --filters "Name=tag:Project,Values=$p" \
    --query 'Volumes[].VolumeId' --output text
  np_leftover_tagged eks_cluster eks:cluster \
    "aws eks delete-cluster --region $r --name %ID%"
  np_leftover_tagged rds_cluster rds:cluster \
    "aws rds delete-db-cluster --region $r --skip-final-snapshot --db-cluster-identifier %ID%"
  np_leftover_tagged opensearch_collection aoss:collection \
    "aws opensearchserverless delete-collection --region $r --id %ID%"
  np_leftover_tagged log_group logs:log-group \
    "aws logs delete-log-group --region $r --log-group-name %ID%" logname
  # Agent resources.
  np_leftover_tagged lambda_function lambda:function \
    "aws lambda delete-function --region $r --function-name %ID%" lastcolon
  np_leftover_tagged state_machine states:stateMachine \
    "aws stepfunctions delete-state-machine --region $r --state-machine-arn %ID%"
  np_leftover_tagged dynamodb_table dynamodb:table \
    "aws dynamodb delete-table --region $r --table-name %ID%" lastseg
  np_leftover_tagged s3_bucket s3:bucket \
    "aws s3api delete-bucket --region $r --bucket %ID%   (empty all object versions first)" lastcolon
  np_leftover_tagged bedrock_knowledge_base bedrock:knowledge-base \
    "aws bedrock-agent delete-knowledge-base --region $r --knowledge-base-id %ID%" lastseg
  np_leftover_describe s3vectors_bucket \
    "aws s3vectors delete-vector-bucket --region $r --vector-bucket-name %ID%   (delete its indexes first)" \
    s3vectors list-vector-buckets --region "$r" --prefix "${NP_S3VECTORS_PREFIX:-northpay-cloudops}" \
    --query 'vectorBuckets[].vectorBucketName' --output text

  n=${#LEFTOVER_TYPE[@]}
  if [ "$n" -eq 0 ]; then
    echo "Leftover report: no tagged resources (Project=$p) remain."
    return 0
  fi
  echo "Leftover report: $n resource(s) still present (Project=$p):"
  i=0
  while [ "$i" -lt "$n" ]; do
    echo "  ${LEFTOVER_TYPE[$i]}  ${LEFTOVER_ID[$i]}"
    echo "    delete: ${LEFTOVER_SUGGESTION[$i]}"
    i=$((i + 1))
  done
  return 1
}

# ---------------------------------------------------------------------------
# np_teardown_run [--dry-run] [--all]
# Order: stop running Step Functions executions (wait until none run), empty
# the runbooks bucket, terraform destroy (skipped when state is empty),
# leftover report (always after the destroy step, success or failure), then
# with --all the Bootstrap_Stack.
# Returns 0 only when everything succeeded and the report is empty.
# If a cleanup wait times out, terraform destroy is NOT run (the dependent
# resources are still live); the leftover report still runs.
# ---------------------------------------------------------------------------
np_teardown_run() {
  local dry="false" all="false" rc=0 cleanup_ok=1 destroy_failed=0
  local envdir state out drc names repos selected list bstate
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) dry="true" ;;
      --all) all="true" ;;
      *) np_err "np_teardown_run: unknown option '$1'"; return 2 ;;
    esac
    shift
  done

  if [ "$all" = "true" ]; then
    selected="$(np_teardown_select_resources --all)"
  else
    selected="$(np_teardown_select_resources)"
  fi
  envdir="$(np_td_env_dir)"

  # Cleanup before terraform destroy (agent). Read-only listing also happens in
  # dry-run so the plan shows what would be stopped.

  # Step 1: stop running Step Functions executions, then wait for them to end.
  list="$(np_td_list_running_executions)" || cleanup_ok=0
  if [ "$cleanup_ok" = "1" ]; then
    np_td_stop_executions "$dry" "$list" || cleanup_ok=0
  fi
  if [ "$cleanup_ok" = "1" ] && [ "$dry" != "true" ]; then
    np_td_wait "Step Functions executions to stop" np_td_executions_gone || cleanup_ok=0
  fi

  # Step 2: empty the runbooks bucket so terraform can delete it.
  if [ "$cleanup_ok" = "1" ]; then
    np_td_empty_runbooks_bucket "$dry" || cleanup_ok=0
  fi

  # Step 3: terraform destroy of the Environment_Stack.
  if [ "$cleanup_ok" != "1" ]; then
    np_err "Cleanup did not complete; not running terraform destroy while dependent resources remain."
    rc=1
  else
    if ! state="$(np_tf_state_list "$envdir" 2>/dev/null)"; then
      state="unknown"
    fi
    if [ -z "$state" ]; then
      np_info "Terraform state for $envdir is empty; nothing to destroy."
    elif [ "$dry" = "true" ]; then
      echo "[dry-run] would terraform destroy $envdir"
    else
      echo "Running terraform destroy on $envdir"
      out="$(np_tf_destroy "$envdir" 2>&1)"
      drc=$?
      printf '%s\n' "$out"
      if [ $drc -ne 0 ]; then
        destroy_failed=1
        rc=1
        np_err "terraform destroy failed."
        printf '%s\n' "$out" | awk '/^Error:/ { print "  failing: " $0 } /^ *with / { print "  resource: " $0 }' >&2
      fi
    fi
  fi

  # Step 4: leftover report. Always after the destroy step, never in dry-run
  # (nothing was deleted, so it would only list the live environment).
  if [ "$dry" != "true" ]; then
    np_leftover_report || rc=1
  fi

  # Step 5: --all, after the Environment_Stack steps succeeded and nothing is left.
  case "$selected" in
    *bootstrap\|*)
      bstate="present"
      if bstate="$(np_tf_bootstrap_state_list 2>/dev/null)"; then
        [ -n "$bstate" ] || bstate="gone"
      else
        bstate="present"
      fi
      if [ "$bstate" = "gone" ] && { [ "$dry" = "true" ] || [ $rc -eq 0 ]; }; then
        echo "Bootstrap_Stack is already destroyed; nothing to do for --all."
      elif [ "$dry" = "true" ]; then
        if [ $rc -eq 0 ] || [ "$cleanup_ok" = "1" ]; then
          echo "[dry-run] would terraform apply force_destroy_state=true on the Bootstrap_Stack"
          echo "[dry-run] would terraform destroy the Bootstrap_Stack"
          echo "[dry-run] would remove $envdir/backend.hcl"
        fi
      elif [ $rc -ne 0 ]; then
        np_err "Environment_Stack teardown did not finish cleanly; leaving the Bootstrap_Stack, state bucket and ECR repositories in place."
      else
        names="$(printf '%s\n' "$selected" | awk -F'|' '$1 == "state-bucket" { print $2 }')"
        repos="$(printf '%s\n' "$selected" | awk -F'|' '$1 == "ecr-repository" { printf "%s%s", sep, $2; sep = ", " }')"
        echo "--all will PERMANENTLY delete the Persistent_Resources:"
        echo "  State bucket:      $names (and all Terraform state in it)"
        echo "  ECR repositories:  ${repos:-(none configured)} (and all images)"
        if np_confirm "Delete the state bucket $names and ECR repositories ${repos:-(none)}?"; then
          if np_tf_destroy_bootstrap; then
            rm -f "$envdir/backend.hcl"
            echo "Bootstrap_Stack destroyed; removed $envdir/backend.hcl."
          else
            np_err "Bootstrap_Stack destroy failed."
            rc=1
          fi
        else
          echo "Declined. Bootstrap_Stack, state bucket and ECR repositories left in place."
        fi
      fi
      ;;
  esac

  [ "$destroy_failed" = "0" ] || rc=1
  return $rc
}
