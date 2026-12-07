# shellcheck shell=bash
# Test stub for np_aws_call. Sourced by run_bash() before common.sh.
#
# NP_STUB_FILE   tab-separated canned responses, one per line:
#                  <args prefix><TAB><exit code><TAB><stdout>
#                The first line whose "args prefix" is a prefix of the joined
#                call arguments wins. "\n" in stdout becomes a newline.
# NP_STUB_CALLS  if set, every call's joined arguments are appended to it.
# Unmatched calls print an error to stderr and return 127.
np_aws_call() {
  local args="$*" key rc out
  if [ -n "${NP_STUB_CALLS:-}" ]; then
    printf '%s\n' "$args" >>"$NP_STUB_CALLS"
  fi
  if [ -n "${NP_STUB_FILE:-}" ] && [ -f "$NP_STUB_FILE" ]; then
    while IFS="$(printf '\t')" read -r key rc out || [ -n "$key" ]; do
      [ -z "$key" ] && continue
      case "$args" in
        "$key"*)
          printf '%b' "$out"
          [ -n "$out" ] && printf '\n'
          return "${rc:-0}"
          ;;
      esac
    done <"$NP_STUB_FILE"
  fi
  echo "np_aws_call stub: no canned response for: $args" >&2
  return 127
}
