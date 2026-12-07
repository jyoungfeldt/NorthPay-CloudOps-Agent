#!/usr/bin/env bash
# NorthPay CloudOps agent: on-demand launcher.
#
#   launch.sh preflight [--region R]
#   launch.sh bootstrap [--region R] [--yes]
#   launch.sh up        [--region R] [--hours N] [--plan-only] [--override-cost-limit] [--yes]
#   launch.sh status    [--region R]
#
# Bash 3.2 compatible. Uses `set -u` only: no `set -e`, because the sourced
# library returns non-zero for ordinary outcomes (a failed check, a declined
# prompt) that this script handles explicitly.

set -u

LAUNCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$LAUNCH_DIR"
export REPO_ROOT
# shellcheck source=scripts/lib/common.sh
. "$LAUNCH_DIR/scripts/lib/common.sh"

# Idle_Cost basis (Bootstrap_Stack has no hourly charge; only storage remains).
# Assumptions: the Terraform state bucket plus its versions stay under 1 GB at
# $0.023 per GB-month. Runbooks (markdown) and S3 Vectors data exist only while
# a session is up (teardown.sh removes them) and are below 0.1 GB, priced at the
# same rate. The agent bootstrap creates no ECR repositories by default, so ECR
# storage is 0 GB unless IDLE_ECR_GB is set. The IAM role, OIDC provider and
# Budget are free. Result: about $0.03 per month, below $1.00.
IDLE_S3_GB="${IDLE_S3_GB:-1}"
IDLE_S3_USD_PER_GB_MONTH="0.023"
IDLE_RUNBOOKS_VECTORS_GB="${IDLE_RUNBOOKS_VECTORS_GB:-0.1}"
IDLE_ECR_GB="${IDLE_ECR_GB:-0}"
IDLE_ECR_USD_PER_GB_MONTH="0.10"
IDLE_COST_TARGET_USD="1.00"

SESSION_WARN_HOURS="${SESSION_WARN_HOURS:-8}"

usage() {
  cat <<'EOF'
Usage:
  launch.sh preflight [--region R]
  launch.sh bootstrap [--region R] [--yes]
  launch.sh up        [--region R] [--hours N] [--plan-only] [--override-cost-limit] [--yes]
  launch.sh status    [--region R]

Subcommands:
  preflight   Read-only checks of the account and Region. Exits non-zero if a
              required check fails.
  bootstrap   Create the Bootstrap_Stack (state bucket, GitHub OIDC provider, CI
              role, optional ECR repositories, AWS Budget). It has no hourly
              charge. Runs preflight first. Requires BUDGET_EMAIL. An OIDC
              provider or Budget that already exists in the account (for
              example from the EKS platform stack) is detected and reused.
  up          Launch the Environment_Stack (billable). Runs preflight, shows a
              per-component cost estimate, enforces MAX_SESSION_COST_USD, asks
              for confirmation, then runs terraform apply. --plan-only stops
              after terraform plan. Requires NOTIFICATION_EMAIL or BUDGET_EMAIL.
  status      Report whether a session is active, billable resources found,
              the estimated hourly cost, and the monthly Idle_Cost when idle.

Flags:
  --region R              AWS Region (default: AWS_REGION).
  --hours N               Planned session length for the cost estimate (up).
  --plan-only             Run terraform plan only (up).
  --override-cost-limit   Allow a session estimate above MAX_SESSION_COST_USD
                          (up; still needs confirmation).
  --yes                   Confirm prompts without asking (sets NP_ASSUME_YES=1).
  -h, --help              Show this help.

Environment variables:
  AWS_REGION                   Region when --region is not given.
  BUDGET_EMAIL                 Required by bootstrap: address for budget alerts.
                               There is no default.
  NOTIFICATION_EMAIL           Address for approval notifications (SNS), passed
                               to the Environment_Stack. Falls back to
                               BUDGET_EMAIL. Required by up.
  NP_ECR_REPOS                 Space-separated ECR repositories for bootstrap
                               (default: none).
  NP_BOOTSTRAP_TF_ARGS         Extra terraform arguments for bootstrap/.
  SESSION_WARN_HOURS           Hours after which status warns that a session is
                               still billing (default 8).

Settings in scripts/budget.conf: MONTHLY_BUDGET_LIMIT_USD, MAX_SESSION_COST_USD.
Usage per hour for the estimate: PRICE_DEFAULT_USAGE_PER_HOUR in scripts/price-table.sh.
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
SUBCOMMAND=""
OPT_REGION=""
OPT_HOURS="4"
OPT_PLAN_ONLY=0
OPT_OVERRIDE=0

parse_args() {
  if [ $# -eq 0 ]; then
    usage >&2
    return 2
  fi
  case "$1" in
    -h|--help|help) usage; exit 0 ;;
  esac
  SUBCOMMAND="$1"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --region)
        if [ $# -lt 2 ] || [ -z "$2" ]; then np_err "--region requires a value."; return 2; fi
        OPT_REGION="$2"; shift 2 ;;
      --region=*) OPT_REGION="${1#--region=}"; shift ;;
      --hours)
        if [ $# -lt 2 ] || [ -z "$2" ]; then np_err "--hours requires a value."; return 2; fi
        OPT_HOURS="$2"; shift 2 ;;
      --hours=*) OPT_HOURS="${1#--hours=}"; shift ;;
      --plan-only) OPT_PLAN_ONLY=1; shift ;;
      --override-cost-limit) OPT_OVERRIDE=1; shift ;;
      --yes|-y) NP_ASSUME_YES=1; export NP_ASSUME_YES; shift ;;
      -h|--help) usage; exit 0 ;;
      *) np_err "Unknown argument '$1'."; usage >&2; return 2 ;;
    esac
  done
  case "$OPT_HOURS" in
    ''|*[!0-9.]*|.|*.*.*) np_err "--hours must be a positive number (got '$OPT_HOURS')."; return 2 ;;
  esac
  return 0
}

# Resolve account and Region, then print them (Requirement 2.1).
resolve_and_print() {
  if [ -n "$OPT_REGION" ]; then
    np_resolve_account_and_region --region "$OPT_REGION" || return 1
  else
    np_resolve_account_and_region || return 1
  fi
  echo "Account:  $NP_ACCOUNT_ID"
  echo "Region:   $NP_REGION"
  echo "Identity: $NP_IDENTITY_ARN"
  return 0
}

# security_hub_note: one line when the security_hub preflight check passed
# (Security Hub enabled). Its per-check charges are outside this stack.
security_hub_note() {
  local i n=${#CHECK_NAME[@]}
  i=0
  while [ "$i" -lt "$n" ]; do
    if [ "${CHECK_NAME[$i]}" = "security_hub" ] && [ "${CHECK_STATUS[$i]}" = "PASS" ]; then
      echo "NOTE: Security Hub is enabled; its per-check and finding-ingestion charges are billed outside this stack and continue after teardown."
      return 0
    fi
    i=$((i + 1))
  done
  return 0
}

# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------
cmd_preflight() {
  resolve_and_print || return 1
  echo
  if ! np_run_preflight; then
    np_err "Preflight failed: at least one required check did not pass."
    return 1
  fi
  security_hub_note
  return 0
}

# ---------------------------------------------------------------------------
# bootstrap
# ---------------------------------------------------------------------------

# github_repo_from_remote: prints owner/repo from `git remote get-url origin`.
github_repo_from_remote() {
  local url
  url="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null)" || return 1
  [ -n "$url" ] || return 1
  url="${url%.git}"
  url="${url%/}"
  case "$url" in
    *github.com[:/]*) url="${url#*github.com[:/]}" ;;
    *) return 1 ;;
  esac
  case "$url" in
    */*/*|*/|/*|'') return 1 ;;
    */*) printf '%s' "$url" ;;
    *) return 1 ;;
  esac
}

# ecr_repositories_json: NP_ECR_REPOS (space separated, default none) as a JSON list.
ecr_repositories_json() {
  local repo out="" sep=""
  for repo in ${NP_ECR_REPOS:-}; do
    out="$out$sep\"$repo\""
    sep=","
  done
  printf '[%s]' "$out"
}

bootstrap_dir() {
  printf '%s' "${NP_BOOTSTRAP_DIR:-$REPO_ROOT/bootstrap}"
}

# Prints the resources in the Bootstrap_Stack state, if any.
bootstrap_state_list() {
  terraform -chdir="$(bootstrap_dir)" state list 2>/dev/null
}

cmd_bootstrap() {
  local bdir email repo budget_start state_out managed=0 failed=0
  bdir="$(bootstrap_dir)"

  resolve_and_print || return 1
  echo
  if ! np_run_preflight; then
    np_err "Preflight failed. Fix the failed required checks before running bootstrap."
    return 1
  fi
  security_hub_note
  echo

  if ! np_account_guard; then
    np_err "Account change not confirmed."
    return 1
  fi

  # BUDGET_EMAIL is required and never defaulted.
  email="${BUDGET_EMAIL:-}"
  if [ -z "$email" ]; then
    np_err "BUDGET_EMAIL is not set. Export the address that should receive budget alerts, for example: export BUDGET_EMAIL=you@example.com"
    return 1
  fi
  if ! np_valid_email "$email"; then
    np_err "BUDGET_EMAIL '$email' is not a valid email address."
    return 1
  fi

  if ! repo="$(github_repo_from_remote)"; then
    np_err "Could not derive owner/repo from 'git remote get-url origin' (expected a github.com remote)."
    return 1
  fi
  budget_start="$(date +%Y-%m-01_00:00)"

  # Decide create_* flags. Detection only applies when the bootstrap state is
  # empty; otherwise Terraform already manages these resources and false would
  # plan to destroy them. The OIDC provider and the Budget are account-wide, so
  # the EKS platform bootstrap may already have created them.
  state_out="$(bootstrap_state_list)"
  [ -n "$state_out" ] && managed=1
  local create_oidc="true" create_budget="true"
  if [ "$managed" -eq 1 ]; then
    echo "Bootstrap state already manages resources; keeping create_oidc_provider=true and create_budget=true so Terraform does not destroy them."
  else
    echo "Bootstrap state is empty; checking which account-wide resources already exist..."
    if ! np_detect_bootstrap_state; then
      np_err "Could not inspect existing Bootstrap resources."
      np_log bootstrap "" failed
      return 1
    fi
    create_oidc="$NP_CREATE_OIDC_PROVIDER"
    create_budget="$NP_CREATE_BUDGET"
    # The state bucket and ECR repositories have no create_* variable, so a
    # pre-existing one would make apply fail with "already exists".
    if [ "$NP_CREATE_STATE_BUCKET" = "false" ]; then
      np_err "State bucket $(np_state_bucket_name "$NP_ACCOUNT_ID") already exists but is not in the Bootstrap state. Import it (terraform -chdir=bootstrap import aws_s3_bucket.state <bucket>) or restore the bootstrap state, then retry."
      np_log bootstrap "" failed
      return 1
    fi
    local all_repos="${NP_ECR_REPOS:-}" r present=""
    for r in $all_repos; do
      case " $NP_CREATE_ECR_REPOS " in *" $r "*) ;; *) present="$present $r" ;; esac
    done
    if [ -n "$present" ]; then
      np_err "ECR repositories already exist but are not in the Bootstrap state:$present. Import them or restore the bootstrap state, then retry."
      np_log bootstrap "" failed
      return 1
    fi
  fi

  echo
  echo "Bootstrap will create (Region $NP_REGION, account $NP_ACCOUNT_ID):"
  echo "  - S3 state bucket $(np_state_bucket_name "$NP_ACCOUNT_ID") (versioned, encrypted)"
  if [ "$create_oidc" = "true" ]; then
    echo "  - GitHub OIDC provider"
  else
    echo "  - (skipped) GitHub OIDC provider already exists"
  fi
  echo "  - CI IAM role for $repo"
  echo "  - ECR repositories: ${NP_ECR_REPOS:-(none)}"
  if [ "$create_budget" = "true" ]; then
    echo "  - AWS Budget \$${MONTHLY_BUDGET_LIMIT_USD:-25}/month, alerts to $email"
  else
    echo "  - (skipped) AWS Budget already exists"
  fi
  echo
  echo "The Bootstrap_Stack has no hourly charge. Only a few cents per month for S3 storage remain while idle."
  echo

  if ! np_confirm "Apply the Bootstrap_Stack?"; then
    echo "Bootstrap not confirmed. Nothing was changed."
    return 1
  fi

  local -a tfvars
  tfvars=(
    -var "region=$NP_REGION"
    -var "project=northpay-agent"
    -var "github_repo=$repo"
    -var "state_key_prefix=cloudops-agent"
    -var "ecr_repositories=$(ecr_repositories_json)"
    -var "budget_limit_usd=${MONTHLY_BUDGET_LIMIT_USD:-25}"
    -var "budget_start=$budget_start"
    -var "budget_email=$email"
    -var "create_oidc_provider=$create_oidc"
    -var "create_budget=$create_budget"
  )

  # shellcheck disable=SC2086
  if ! terraform -chdir="$bdir" init -input=false; then
    failed=1
  elif ! terraform -chdir="$bdir" apply -input=false -auto-approve "${tfvars[@]}" ${NP_BOOTSTRAP_TF_ARGS:-}; then
    failed=1
  fi
  if [ "$failed" -ne 0 ]; then
    np_err "Bootstrap terraform apply failed."
    np_log bootstrap "" failed
    return 1
  fi

  if ! np_require_terraform_backend; then
    np_err "Bootstrap applied, but backend.hcl could not be written."
    np_log bootstrap "" failed
    return 1
  fi
  np_log bootstrap
  echo
  echo "Bootstrap complete. backend.hcl written to terraform/environments/dev/."
  return 0
}

# ---------------------------------------------------------------------------
# up
# ---------------------------------------------------------------------------

# print_estimate_table EST: line items, hourly total and session total.
print_estimate_table() {
  printf '%s\n' "$1" | awk -F'|' '
    BEGIN { printf "  %-30s %12s %8s %12s\n", "Component", "USD/unit", "Qty/h", "USD/hour" }
    $1 == "hourly_total" || $1 == "session_total" { next }
    { printf "  %-30s %12.6f %8s %12.6f\n", $1, $2, $3, $4 }'
  printf '%s\n' "$1" | awk -F'|' -v h="$OPT_HOURS" '
    $1 == "hourly_total"  { printf "  Hourly total:  $%.4f\n", $2 }
    $1 == "session_total" { printf "  Session total: $%.4f for %s hour(s)\n", $2, h }'
}

# notification_email: NOTIFICATION_EMAIL, else BUDGET_EMAIL.
notification_email() {
  printf '%s' "${NOTIFICATION_EMAIL:-${BUDGET_EMAIL:-}}"
}

cmd_up() {
  local env_dir est session hourly email model_id kb_id
  env_dir="$(np_td_env_dir)"
  resolve_and_print || return 1
  echo
  if ! np_run_preflight; then
    np_err "Preflight failed. Fix the failed required checks before running up."
    return 1
  fi
  security_hub_note
  echo
  if ! np_account_guard; then
    np_err "Account change not confirmed."
    return 1
  fi

  # The Environment_Stack requires notification_email (no default).
  email="$(notification_email)"
  if [ -z "$email" ]; then
    np_err "NOTIFICATION_EMAIL is not set (and BUDGET_EMAIL is empty). Export the address for approval notifications, for example: export NOTIFICATION_EMAIL=you@example.com"
    return 1
  fi
  if ! np_valid_email "$email"; then
    np_err "Notification email '$email' is not a valid email address."
    return 1
  fi

  if ! np_write_tfvars; then
    np_err "Could not write launch.auto.tfvars."
    return 1
  fi
  if [ ! -f "$env_dir/backend.hcl" ]; then
    np_err "$env_dir/backend.hcl not found. Run './launch.sh bootstrap' first to create the state bucket and backend.hcl."
    return 1
  fi

  NP_ENABLED_COMPONENTS="${PRICE_DEFAULT_USAGE_PER_HOUR:-}${NP_VECTOR_EXTRA_COMPONENTS:+ $NP_VECTOR_EXTRA_COMPONENTS}"
  if ! est="$(np_estimate_cost "$OPT_HOURS")"; then
    np_err "Could not compute the cost estimate."
    return 1
  fi
  # np_estimate_cost ran in a subshell; recompute the Region fallback flag here.
  if [ "$NP_REGION" = "${PRICE_REGION:-}" ]; then NP_PRICE_REGION_WARNING=0; else NP_PRICE_REGION_WARNING=1; fi
  session="$(printf '%s\n' "$est" | awk -F'|' '$1 == "session_total" { print $2 }')"
  hourly="$(printf '%s\n' "$est" | awk -F'|' '$1 == "hourly_total" { print $2 }')"
  echo "Estimated cost (Price_Table ${PRICE_REGION:-?}, verified ${PRICE_LAST_VERIFIED:-?}):"
  print_estimate_table "$est"
  if [ "$NP_PRICE_REGION_WARNING" = "1" ]; then
    echo "WARNING: no prices for Region '$NP_REGION'; the estimate uses ${PRICE_REGION} prices."
  fi
  echo "Assumptions: usage per hour is PRICE_DEFAULT_USAGE_PER_HOUR in scripts/price-table.sh (about 60 agent turns per hour)."
  echo "  The agent is pay per use (Bedrock tokens, Lambda, Step Functions, DynamoDB); there is no cluster."
  if [ -n "${NP_VECTOR_EXTRA_COMPONENTS:-}" ]; then
    echo "  Vector store: OpenSearch Serverless fallback (${NP_VECTOR_EXTRA_COMPONENTS}), billed hourly while it exists."
  else
    echo "  Vector store: S3 Vectors (no hourly charge)."
  fi
  if awk -v h="$OPT_HOURS" -v w="${SESSION_WARN_HOURS:-8}" 'BEGIN { exit !(h + 0 > w + 0) }'; then
    echo "WARNING: --hours $OPT_HOURS is longer than ${SESSION_WARN_HOURS:-8} hours. Remember to run teardown.sh when done."
  fi

  # Sibling session check: called directly so it can set NP_SIBLING_* here.
  np_detect_sibling_session
  np_print_combined_cost "${hourly:-0}"
  echo

  if ! np_cost_gate "$session" "${MAX_SESSION_COST_USD:-}" "$OPT_OVERRIDE"; then
    np_err "Cost gate refused the launch. Nothing was changed."
    return 1
  fi

  local -a tfvars
  tfvars=(-var "aws_region=$NP_REGION" -var "notification_email=$email")

  if [ "$OPT_PLAN_ONLY" -eq 1 ]; then
    if ! terraform -chdir="$env_dir" init -input=false -backend-config=backend.hcl; then
      np_err "terraform init failed."
      np_log up "$session" failed
      return 1
    fi
    if ! terraform -chdir="$env_dir" plan -input=false "${tfvars[@]}"; then
      np_err "terraform plan failed."
      np_log up "$session" failed
      return 1
    fi
    echo
    echo "Plan only: nothing was applied. Estimated session cost: \$$session for $OPT_HOURS hour(s)."
    np_log up "$session"
    return 0
  fi

  if ! np_confirm "Launch the Environment_Stack in $NP_REGION (billable, about \$$session for $OPT_HOURS hour(s))?"; then
    echo "Launch not confirmed. Nothing was changed."
    return 1
  fi

  # Apply is only reachable past the confirmation above.
  if ! terraform -chdir="$env_dir" init -input=false -backend-config=backend.hcl; then
    np_err "terraform init failed."
    np_log up "$session" failed
    return 1
  fi
  if ! terraform -chdir="$env_dir" apply -input=false -auto-approve "${tfvars[@]}"; then
    np_err "terraform apply failed. Run teardown.sh to remove anything that was created."
    np_log up "$session" failed
    return 1
  fi

  model_id="$(terraform -chdir="$env_dir" output -raw bedrock_model_id 2>/dev/null)"
  kb_id="$(terraform -chdir="$env_dir" output -raw knowledge_base_id 2>/dev/null)"
  np_log up "$session"
  echo
  echo "Environment_Stack is up. It bills until you run teardown.sh. Estimated session cost: \$$session for $OPT_HOURS hour(s)."
  echo
  echo "Terraform outputs:"
  echo "  bedrock_model_id:  ${model_id:-(not available)}"
  echo "  knowledge_base_id: ${kb_id:-(not available)}"
  echo
  echo "Next steps:"
  [ -n "$model_id" ] && echo "  export BEDROCK_MODEL_ID=$model_id"
  if [ -n "$kb_id" ]; then
    echo "  Start a knowledge base ingestion job so the runbooks are searchable:"
    echo "    aws bedrock-agent list-data-sources --knowledge-base-id $kb_id --region $NP_REGION"
    echo "    aws bedrock-agent start-ingestion-job --knowledge-base-id $kb_id --data-source-id <data-source-id> --region $NP_REGION"
  fi
  echo "  Confirm the SNS email subscription: open the AWS Notifications message sent to $email and choose Confirm subscription."
  echo "  Confirm Bedrock model access for ${model_id:-$NP_BEDROCK_MODEL_ID} and $NP_BEDROCK_EMBED_MODEL_ID in the Bedrock console (preflight cannot verify entitlement)."
  return 0
}

# ---------------------------------------------------------------------------
# status
# ---------------------------------------------------------------------------

# iso_to_epoch 2026-01-02T03:04:05Z -> epoch seconds (BSD or GNU date).
iso_to_epoch() {
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null
}

# last_up_timestamp: prints the ISO timestamp of the latest successful "up"
# that has not been followed by a teardown entry; prints nothing otherwise.
last_up_timestamp() {
  [ -f "$NP_LOG_FILE" ] || return 0
  awk '
    $2 == "up" && $0 !~ /result=failed/ { ts = $1 }
    $2 == "teardown" && $0 !~ /result=failed/ { ts = "" }
    END { if (ts != "") print ts }
  ' "$NP_LOG_FILE"
}

count_lines() {
  if [ -z "${1:-}" ]; then echo 0; else printf '%s\n' "$1" | awk 'NF' | wc -l | tr -d ' '; fi
}

cmd_status() {
  local env_dir state_out active=0 lambdas machines tables kbs aoss
  local n_fn n_sm n_tbl n_kb n_aoss est ts now start hourly
  env_dir="$(np_td_env_dir)"

  resolve_and_print || return 1
  echo

  # Active or idle, from the Environment_Stack state.
  if ! state_out="$(np_tf_state_list "$env_dir")"; then
    np_err "Could not read the Environment_Stack state."
    return 1
  fi
  [ -n "$state_out" ] && active=1

  # Billable resources, read-only, by the Project tag.
  lambdas="$(np_td_tagged_arns lambda:function)" || { np_err "Tag query for Lambda functions failed."; return 1; }
  machines="$(np_td_tagged_arns states:stateMachine)" || { np_err "Tag query for Step Functions state machines failed."; return 1; }
  tables="$(np_td_tagged_arns dynamodb:table)" || { np_err "Tag query for DynamoDB tables failed."; return 1; }
  kbs="$(np_td_tagged_arns bedrock:knowledge-base)" || { np_err "Tag query for knowledge bases failed."; return 1; }
  aoss="$(np_td_tagged_arns aoss:collection)" || { np_err "Tag query for OpenSearch Serverless collections failed."; return 1; }

  n_fn="$(count_lines "$lambdas")"
  n_sm="$(count_lines "$machines")"
  n_tbl="$(count_lines "$tables")"
  n_kb="$(count_lines "$kbs")"
  n_aoss="$(count_lines "$aoss")"

  echo "Resources found (tag Project=$NP_PROJECT_TAG):"
  echo "  Lambda functions:        $n_fn"
  echo "  Step Functions machines: $n_sm"
  echo "  DynamoDB tables:         $n_tbl"
  echo "  Knowledge bases:         $n_kb"
  echo "  OpenSearch collections:  $n_aoss"
  echo

  if [ "$active" -eq 1 ] || [ "$n_fn" -gt 0 ] || [ "$n_sm" -gt 0 ] || [ "$n_tbl" -gt 0 ] || [ "$n_kb" -gt 0 ] || [ "$n_aoss" -gt 0 ]; then
    echo "State: ACTIVE"
    active=1
  else
    echo "State: IDLE"
  fi
  echo

  # Estimated hourly cost with the same estimator `up` uses. The agent bills
  # per use, so the usage-per-hour line applies only while resources exist. An
  # OpenSearch Serverless collection adds its 2 OCU hourly charge.
  if [ "$active" -eq 1 ]; then
    NP_ENABLED_COMPONENTS="${PRICE_DEFAULT_USAGE_PER_HOUR:-}"
    [ "$n_aoss" -gt 0 ] && NP_ENABLED_COMPONENTS="$NP_ENABLED_COMPONENTS opensearch_ocu:2"
  else
    NP_ENABLED_COMPONENTS=""
  fi
  hourly=0
  if est="$(np_estimate_cost 1)"; then
    hourly="$(printf '%s\n' "$est" | awk -F'|' '$1 == "hourly_total" { print $2 }')"
    echo "Estimated hourly cost (Price_Table ${PRICE_REGION:-?}, verified ${PRICE_LAST_VERIFIED:-?}):"
    printf '%s\n' "$est" | awk -F'|' '
      $1 == "hourly_total" || $1 == "session_total" { next }
      $3 + 0 > 0 { printf "  %-30s %s x $%s = $%s per hour\n", $1, $3, $2, $4 }'
    printf '%s\n' "$est" | awk -F'|' '$1 == "hourly_total" { printf "  Total: $%s per hour\n", $2 }'
    [ "$active" -eq 1 ] && echo "  Pay per use: the figure assumes the typical interactive usage in PRICE_DEFAULT_USAGE_PER_HOUR."
  else
    np_err "Could not compute the hourly estimate."
  fi

  # Sibling session check: called directly so it can set NP_SIBLING_* here.
  np_detect_sibling_session
  np_print_combined_cost "${hourly:-0}"
  echo

  if [ "$active" -eq 0 ]; then
    local idle
    idle="$(awk -v s="$IDLE_S3_GB" -v r="$IDLE_RUNBOOKS_VECTORS_GB" -v sp="$IDLE_S3_USD_PER_GB_MONTH" -v e="$IDLE_ECR_GB" -v ep="$IDLE_ECR_USD_PER_GB_MONTH" \
      'BEGIN { printf "%.2f", (s + r) * sp + e * ep }')"
    echo "Idle_Cost: about \$$idle per month (target at most \$$IDLE_COST_TARGET_USD)."
    echo "  Basis: Bootstrap_Stack has no hourly charge; estimate is ${IDLE_S3_GB} GB of Terraform state plus ${IDLE_RUNBOOKS_VECTORS_GB} GB of runbooks and vector storage at \$$IDLE_S3_USD_PER_GB_MONTH/GB-month, and ${IDLE_ECR_GB} GB of ECR images at \$$IDLE_ECR_USD_PER_GB_MONTH/GB-month."
    echo "  Security Hub charges, if enabled, are separate and not included."
  else
    ts="$(last_up_timestamp)"
    if [ -n "$ts" ]; then
      start="$(iso_to_epoch "$ts")"
      now="$(date -u +%s)"
      if [ -n "$start" ]; then
        echo "Last 'up': $ts"
        np_session_age_warning "$start" "$now" "$SESSION_WARN_HOURS"
      fi
    else
      echo "No 'up' timestamp in the run log; cannot report session age. Run teardown.sh when you are done."
    fi
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
main() {
  parse_args "$@" || return $?
  case "$SUBCOMMAND" in
    preflight) cmd_preflight ;;
    bootstrap) cmd_bootstrap ;;
    up)        cmd_up ;;
    status)    cmd_status ;;
    *)
      np_err "Unknown subcommand '$SUBCOMMAND'."
      usage >&2
      return 2
      ;;
  esac
}

main "$@"
exit $?
