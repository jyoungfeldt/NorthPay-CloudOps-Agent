# shellcheck shell=bash
# Stub-based tests for the cross-repo session warning (task 10.3, Req 11.4).

# Stub: np_aws_call answers by service. Variables choose the outcome:
#   SIB_TAG  = count | error      SIB_EC2 = count | error
_sib_stub() {
  NP_REGION=us-east-2
  np_aws_call() {
    case "$1" in
      resourcegroupstaggingapi)
        if [ "$SIB_TAG" = "error" ]; then echo "An error occurred (AccessDenied)"; return 254; fi
        echo "$SIB_TAG" ;;
      ec2)
        if [ "$SIB_EC2" = "error" ]; then echo "An error occurred (UnauthorizedOperation)"; return 254; fi
        echo "$SIB_EC2" ;;
      *) return 1 ;;
    esac
  }
}

test_sibling_active_via_eks_cluster() {
  _sib_stub; SIB_TAG=1; SIB_EC2=0
  np_detect_sibling_session >/dev/null
  assert_eq "1" "$NP_SIBLING_ACTIVE"
  assert_eq "0.2807" "$NP_SIBLING_HOURLY_USD"
}

test_sibling_active_via_ec2_fallback() {
  _sib_stub; SIB_TAG=0; SIB_EC2=2
  np_detect_sibling_session >/dev/null
  assert_eq "1" "$NP_SIBLING_ACTIVE"
  assert_eq "0.2807" "$NP_SIBLING_HOURLY_USD"
}

test_sibling_inactive() {
  _sib_stub; SIB_TAG=0; SIB_EC2=0
  local out
  np_detect_sibling_session >/dev/null
  assert_eq "0" "$NP_SIBLING_ACTIVE"
  assert_eq "0" "$NP_SIBLING_HOURLY_USD"
  np_print_combined_cost 0.10 >/tmp/np_sib_out.$$
  assert_eq "" "$(cat /tmp/np_sib_out.$$)" "nothing printed when inactive"
  rm -f /tmp/np_sib_out.$$
}

test_sibling_query_error_is_unknown_and_never_fails() {
  _sib_stub; SIB_TAG=error; SIB_EC2=error
  local out rc
  out="$(np_detect_sibling_session)"
  rc=$?
  assert_eq "0" "$rc" "must not fail the launch"
  assert_contains "$out" "WARN"
  np_detect_sibling_session >/dev/null
  assert_eq "unknown" "$NP_SIBLING_ACTIVE"
  assert_eq "0" "$NP_SIBLING_HOURLY_USD"
}

test_sibling_tag_query_error_but_ec2_finds_session() {
  _sib_stub; SIB_TAG=error; SIB_EC2=1
  np_detect_sibling_session >/dev/null
  assert_eq "1" "$NP_SIBLING_ACTIVE"
}

test_sibling_tag_ok_zero_ec2_error_is_unknown() {
  _sib_stub; SIB_TAG=0; SIB_EC2=error
  np_detect_sibling_session >/dev/null
  assert_eq "unknown" "$NP_SIBLING_ACTIVE"
}

test_sibling_detection_is_read_only() {
  _sib_stub; SIB_TAG=0; SIB_EC2=0
  local seen
  seen="$(mktemp)"
  np_aws_call() {
    case "$*" in
      *get-resources*|*describe-instances*) echo 0 ;;
      *) echo "unexpected: $*" >>"$seen"; return 1 ;;
    esac
  }
  np_detect_sibling_session >/dev/null
  assert_eq "" "$(cat "$seen")"
  rm -f "$seen"
}

test_sibling_tag_and_hourly_are_configurable() {
  _sib_stub; SIB_TAG=1; SIB_EC2=0
  NP_SIBLING_PROJECT_TAG="other-project"
  NP_SIBLING_HOURLY_DEFAULT_USD="0.5"
  local argfile
  argfile="$(mktemp)"
  np_aws_call() { echo "$*" >>"$argfile"; echo 1; }
  np_detect_sibling_session >/dev/null
  assert_contains "$(cat "$argfile")" "Key=Project,Values=other-project"
  rm -f "$argfile"
  assert_eq "0.5" "$NP_SIBLING_HOURLY_USD"
}

test_sibling_invalid_hourly_falls_back_with_warn() {
  _sib_stub; SIB_TAG=1; SIB_EC2=0
  NP_SIBLING_HOURLY_DEFAULT_USD="abc"
  local out
  out="$(np_detect_sibling_session)"
  assert_contains "$out" "WARN"
  np_detect_sibling_session >/dev/null
  assert_eq "0.2807" "$NP_SIBLING_HOURLY_USD"
}

test_combined_cost_sums_agent_and_sibling() {
  NP_SIBLING_ACTIVE=1
  NP_SIBLING_HOURLY_USD=0.2807
  NP_SIBLING_PROJECT_TAG=northpay-eks-platform
  local out
  out="$(np_print_combined_cost 0.5)"
  assert_contains "$out" "WARNING"
  assert_contains "$out" "northpay-eks-platform"
  assert_contains "$out" 'Combined:         $0.7807/hour'
}

test_combined_cost_unknown_prints_note() {
  NP_SIBLING_ACTIVE=unknown
  local out
  out="$(np_print_combined_cost 0.5)"
  assert_contains "$out" "could not confirm"
}

test_combined_cost_rejects_invalid_input() {
  NP_SIBLING_ACTIVE=1
  assert_status 2 np_print_combined_cost abc
}
