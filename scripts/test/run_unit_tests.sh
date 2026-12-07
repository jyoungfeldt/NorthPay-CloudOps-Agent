#!/usr/bin/env bash
# Plain-bash unit test runner (no bats). Bash 3.2 compatible.
#
# Usage: scripts/test/run_unit_tests.sh [test_file ...]
# With no arguments, runs every scripts/test/unit_*.sh file.
# Set REPO_ROOT to run against another repository's scripts/lib/common.sh.
#
# A test file defines functions named test_* and may use the assertion
# helpers below. Each test runs in its own subshell with common.sh sourced.

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "$TEST_DIR/../.." && pwd)}"
export REPO_ROOT

T_FAILS=0
T_PASSES=0
T_CURRENT=""

fail() {
  echo "  FAIL [$T_CURRENT]: $*" >&2
  T_FAILS=$((T_FAILS + 1))
}

assert_eq() { # expected actual [message]
  if [ "$1" != "$2" ]; then fail "${3:-values differ}: expected '$1', got '$2'"; return 1; fi
}

assert_contains() { # haystack needle [message]
  case "$1" in
    *"$2"*) ;;
    *) fail "${3:-missing text}: '$2' not in '$1'"; return 1 ;;
  esac
}

assert_not_contains() { # haystack needle [message]
  case "$1" in
    *"$2"*) fail "${3:-unexpected text}: '$2' found in '$1'"; return 1 ;;
  esac
}

assert_status() { # expected_status command...
  local want="$1" got
  shift
  "$@" >/dev/null 2>&1
  got=$?
  if [ "$want" != "$got" ]; then fail "exit status of '$*': expected $want, got $got"; return 1; fi
}

assert_file_exists() { # path
  [ -e "$1" ] || { fail "file not found: $1"; return 1; }
}

# Runs each test_* function in a subshell with common.sh sourced.
run_test_file() {
  local file="$1" fn before
  # shellcheck disable=SC1090
  . "$file"
  for fn in $(declare -F | awk '{print $3}' | grep '^test_'); do
    T_CURRENT="$(basename "$file"):$fn"
    before=$T_FAILS
    (
      # shellcheck disable=SC1091
      . "$REPO_ROOT/scripts/lib/common.sh" || exit 99
      NP_LOG_FILE="$(mktemp -d)/launch.log"
      export NP_LOG_FILE
      T_FAILS=0
      "$fn"
      [ "$T_FAILS" -eq 0 ]
    )
    local rc=$?
    if [ $rc -ne 0 ] || [ $T_FAILS -ne $before ]; then
      [ $rc -ne 0 ] && echo "  FAIL [$T_CURRENT]: exited $rc" >&2
      T_FAILS=$((T_FAILS + 1))
    else
      T_PASSES=$((T_PASSES + 1))
      echo "  ok   $T_CURRENT"
    fi
    unset -f "$fn"
  done
}

main() {
  local files="$*" f
  if [ -z "$files" ]; then
    files="$(ls "$TEST_DIR"/unit_*.sh 2>/dev/null)"
  fi
  if [ -z "$files" ]; then
    echo "No unit_*.sh test files found in $TEST_DIR"
    return 0
  fi
  for f in $files; do
    run_test_file "$f"
  done
  echo "passed=$T_PASSES failed=$T_FAILS"
  [ "$T_FAILS" -eq 0 ]
}

# Only run when executed directly, so test files can source this for helpers.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
