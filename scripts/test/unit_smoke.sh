# shellcheck shell=bash
# Smoke tests for the bash runner (sourced by run_unit_tests.sh).

test_valid_email_accepts_basic_address() {
  assert_status 0 np_valid_email "a@b.co"
}

test_valid_email_rejects_empty() {
  assert_status 1 np_valid_email ""
}

test_log_appends_line() {
  NP_ACCOUNT_ID=123456789012 NP_REGION=us-east-2 np_log up 1.50
  assert_contains "$(cat "$NP_LOG_FILE")" "account=123456789012"
}
