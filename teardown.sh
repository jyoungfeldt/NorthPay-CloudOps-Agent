#!/usr/bin/env bash
# NorthPay CloudOps agent: tear down an on-demand session.
#
# Usage:
#   ./teardown.sh [--dry-run] [--all] [--region REGION] [--yes] [--help]
#
#   (default)   Destroy the Environment_Stack (Lambda functions, Step Functions,
#               DynamoDB tables, knowledge base, runbooks S3 bucket, Bedrock
#               guardrail) after cleaning up what Terraform cannot do on its own
#               (running Step Functions executions, objects in the runbooks
#               bucket). The state bucket and ECR repositories (Persistent_Resources)
#               are kept.
#   --all       Also destroy the Bootstrap_Stack, the state bucket and the ECR
#               repositories. Asks a second time and names them first.
#   --dry-run   Print what would be done. Makes no changes, asks nothing.
#   --region    Region to use (default: AWS_REGION).
#   --yes       Answer the confirmations with yes (needed when not interactive).
#
# Exit status is non-zero when the destroy failed or the leftover report is not
# empty. All logic lives in scripts/lib/common.sh (np_teardown_run).
#
# Required variables passed to terraform (a destroy needs them to load the config):
#   Environment_Stack, through NP_ENV_TF_ARGS:
#     notification_email  from NOTIFICATION_EMAIL, else BUDGET_EMAIL, else the
#                         placeholder teardown@example.com. The destroy never
#                         reads the value; the notification subscription it
#                         belongs to is deleted. Nothing is sent to it.
#     aws_region          the resolved Region.
#   Bootstrap_Stack (only with --all), through NP_BOOTSTRAP_TF_ARGS:
#     project=northpay-agent, state_key_prefix=cloudops-agent,
#     github_repo  parsed from the "origin" git remote (owner/repo),
#     budget_email from BUDGET_EMAIL when set, else the same placeholder.
#   Anything already in NP_ENV_TF_ARGS or NP_BOOTSTRAP_TF_ARGS is kept and comes first.
#
# Bash 3.2 compatible.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$SCRIPT_DIR"
export REPO_ROOT
# shellcheck source=scripts/lib/common.sh
. "$SCRIPT_DIR/scripts/lib/common.sh"

usage() {
  sed -n '2,/^# Bash 3.2/p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//' -e '$d'
}

DRY_RUN="false"
ALL="false"
REGION_VALUE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN="true" ;;
    --all) ALL="true" ;;
    --yes) NP_ASSUME_YES=1; export NP_ASSUME_YES ;;
    --region)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        np_err "--region requires a value."
        exit 2
      fi
      REGION_VALUE="$2"
      shift
      ;;
    --region=*) REGION_VALUE="${1#--region=}" ;;
    -h|--help) usage; exit 0 ;;
    *)
      np_err "Unknown option '$1'. Use --help."
      exit 2
      ;;
  esac
  shift
done

# github_repo as owner/repo from the origin remote (ssh or https form).
np_td_github_repo() {
  local url
  url="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null)" || return 1
  url="${url%.git}"
  url="${url%/}"
  case "$url" in
    *github.com[:/]*) url="${url##*github.com[:/]}" ;;
    *) return 1 ;;
  esac
  case "$url" in
    */*/*|*/|/*|'') return 1 ;;
    */*) printf '%s' "$url" ;;
    *) return 1 ;;
  esac
}

if [ -n "$REGION_VALUE" ]; then
  np_resolve_account_and_region --region "$REGION_VALUE" || exit 1
else
  np_resolve_account_and_region || exit 1
fi

echo "Account:  $NP_ACCOUNT_ID"
echo "Region:   $NP_REGION"
echo "Identity: $NP_IDENTITY_ARN"

# The Environment_Stack has a required variable (notification_email).
env_email="${NOTIFICATION_EMAIL:-${BUDGET_EMAIL:-teardown@example.com}}"
NP_ENV_TF_ARGS="${NP_ENV_TF_ARGS:-} -var notification_email=$env_email -var aws_region=$NP_REGION"
export NP_ENV_TF_ARGS

if [ "$ALL" = "true" ]; then
  gh_repo="$(np_td_github_repo)" || gh_repo=""
  if [ -z "$gh_repo" ]; then
    if [ "$DRY_RUN" = "true" ]; then
      gh_repo="unknown/unknown"
    else
      np_err "Could not parse github_repo (owner/repo) from the 'origin' git remote. Needed for --all."
      exit 1
    fi
  fi
  email="${BUDGET_EMAIL:-teardown@example.com}"
  NP_BOOTSTRAP_TF_ARGS="${NP_BOOTSTRAP_TF_ARGS:-} -var project=northpay-agent -var github_repo=$gh_repo -var state_key_prefix=cloudops-agent -var budget_email=$email -var region=$NP_REGION"
  export NP_BOOTSTRAP_TF_ARGS
fi

TD_ARGS=""
[ "$DRY_RUN" = "true" ] && TD_ARGS="$TD_ARGS --dry-run"
[ "$ALL" = "true" ] && TD_ARGS="$TD_ARGS --all"

if [ "$DRY_RUN" = "true" ]; then
  echo "Dry run: nothing will be changed and no confirmation is needed."
else
  np_account_guard || { echo "Cancelled."; exit 1; }
  echo
  echo "This will destroy, in account $NP_ACCOUNT_ID, Region $NP_REGION:"
  echo "  - running Step Functions executions (stopped) and the objects in the runbooks S3 bucket (emptied)"
  echo "  - the Environment_Stack in terraform/environments/dev (Lambda functions, Step Functions state machines, DynamoDB tables, knowledge base, S3 buckets, Bedrock guardrail)"
  echo "  There is no cluster in this stack."
  if [ "$ALL" = "true" ]; then
    echo "  - then, after a second confirmation, the Bootstrap_Stack, the Terraform state bucket and the ECR repositories"
  else
    echo "  The state bucket and ECR repositories are kept."
  fi
  if ! np_confirm "Destroy these resources?"; then
    echo "Cancelled. Nothing was changed."
    exit 1
  fi
fi

# shellcheck disable=SC2086
np_teardown_run $TD_ARGS
rc=$?

if [ "$DRY_RUN" != "true" ]; then
  if [ $rc -ne 0 ]; then
    np_log teardown "" failed
    np_err "Teardown finished with problems (destroy failed or resources remain). See the report above."
  else
    np_log teardown
    echo "Teardown complete. No tagged resources remain."
  fi
fi
exit $rc
