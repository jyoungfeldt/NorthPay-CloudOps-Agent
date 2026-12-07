# shellcheck shell=bash
# Stub-based tests for the agent-specific preflight checks (task 10.2).
_pf_ok() { :; }
_pf_stub_all_ok() {
  NP_REGION=us-east-2
  np_chk_identity() { echo 123456789012; }
  np_chk_account_plan() { echo paid; }
  np_chk_s3() { echo 0; }
  np_chk_iam() { echo 0; }
  np_chk_lambda() { echo 10; }
  np_chk_stepfunctions() { echo 0; }
  np_chk_dynamodb() { echo 0; }
  np_chk_sns() { echo 0; }
  np_chk_bedrock() { echo ok; }
  np_chk_bedrock_embedding() { echo ok; }
  np_chk_security_hub() { echo arn; }
  np_chk_guardduty() { echo 1; }
  np_chk_access_analyzer() { echo 1; }
  np_chk_s3_vectors() { echo ok; }
}
test_s3_vectors_pass_keeps_s3_vectors() {
  _pf_stub_all_ok
  np_run_preflight >/dev/null
  assert_eq "true" "$NP_FLAG_S3_VECTORS"
  assert_eq "s3_vectors" "$NP_VECTOR_STORE"
  assert_eq "" "$NP_VECTOR_EXTRA_COMPONENTS"
}
test_s3_vectors_warn_falls_back_with_loud_cost_warning() {
  _pf_stub_all_ok
  np_chk_s3_vectors() { echo "no s3vectors"; return 1; }
  local out; out="$(np_run_preflight)"
  np_run_preflight >/dev/null
  assert_eq "false" "$NP_FLAG_S3_VECTORS"
  assert_eq "opensearch_serverless" "$NP_VECTOR_STORE"
  assert_eq "opensearch_ocu:2" "$NP_VECTOR_EXTRA_COMPONENTS"
  assert_contains "$out" '$0.48/hour'
  NP_TF_ENV_DIR="$(mktemp -d)"
  np_write_tfvars
  assert_contains "$(cat "$NP_TF_ENV_DIR/launch.auto.tfvars")" 'opensearch_serverless'
}
test_bedrock_unknown_entitlement_is_warn_not_pass() {
  NP_REGION=us-east-2
  np_aws_call() {
    case "$*" in
      *get-inference-profile*) echo ACTIVE ;;
      *get-foundation-model*amazon.nova-lite-v1:0*) echo ACTIVE ;;
      *) return 1 ;;
    esac
  }
  np_checks_reset
  np_check bedrock np_chk_bedrock required >/dev/null
  assert_eq "WARN" "${CHECK_STATUS[0]}"
  assert_contains "${CHECK_REASON[0]}" "entitlement"
}
test_bedrock_missing_profile_is_fail() {
  NP_REGION=us-east-2
  np_aws_call() { echo "An error occurred (ResourceNotFoundException): not found"; return 254; }
  np_checks_reset
  np_check bedrock np_chk_bedrock required >/dev/null
  assert_eq "FAIL" "${CHECK_STATUS[0]}"
}
test_bedrock_access_denied_is_warn() {
  NP_REGION=us-east-2
  np_aws_call() { echo "An error occurred (AccessDeniedException): denied"; return 254; }
  np_checks_reset
  np_check bedrock np_chk_bedrock required >/dev/null
  assert_eq "WARN" "${CHECK_STATUS[0]}"
}
test_bedrock_plain_model_id_uses_foundation_model_only() {
  NP_REGION=us-east-2
  NP_BEDROCK_MODEL_ID="amazon.nova-lite-v1:0"
  NP_STUB_CALLS="$(mktemp)"; export NP_STUB_CALLS
  np_aws_call() { echo "$*" >>"$NP_STUB_CALLS"; echo ACTIVE; }
  np_chk_bedrock >/dev/null
  assert_not_contains "$(cat "$NP_STUB_CALLS")" "get-inference-profile"
}
test_required_security_hub_fail_fails_preflight() {
  _pf_stub_all_ok
  np_chk_security_hub() { echo off; return 1; }
  assert_status 1 np_run_preflight
}
