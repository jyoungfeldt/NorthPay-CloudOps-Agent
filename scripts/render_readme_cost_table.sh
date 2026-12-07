#!/usr/bin/env bash
# Render the README session cost table from the Price_Table.
#
# Usage:
#   scripts/render_readme_cost_table.sh                 print the Markdown to stdout
#   scripts/render_readme_cost_table.sh --update FILE   replace the text between
#       <!-- COST_TABLE_START --> and <!-- COST_TABLE_END --> in FILE
#
# Output depends only on scripts/price-table.sh and scripts/lib/common.sh, so
# it is deterministic (no timestamps). Bash 3.2 compatible.
#
# Sibling copy: northpay-eks-platform/scripts/render_readme_cost_table.sh.
# Adapted for the agent: the rows are pay-per-use prices multiplied by the
# per-hour usage in PRICE_DEFAULT_USAGE_PER_HOUR.

set -u

SESSION_HOURS=4
START_MARK='<!-- COST_TABLE_START -->'
END_MARK='<!-- COST_TABLE_END -->'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/price-table.sh"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/lib/common.sh"

usage() {
  echo "Usage: $0 [--update README.md]" >&2
}

# Default-flag component set: the pay-per-use rows with the per-hour usage
# quantities from PRICE_DEFAULT_USAGE_PER_HOUR. The vector store defaults to
# S3 Vectors (pay per use). The OpenSearch Serverless fallback is a note only.
render_table() {
  local estimate rows name price qty total unit hourly="" session="" ocu="" ocu2=""

  NP_REGION="$PRICE_REGION"
  NP_ENABLED_COMPONENTS="$PRICE_DEFAULT_USAGE_PER_HOUR"
  estimate="$(np_estimate_cost "$SESSION_HOURS")" || return 1
  rows="$(np_price_table_lookup "$PRICE_REGION")" || return 1

  echo "| Component | Unit | Price per unit (USD) | Usage per hour | Hourly cost (USD) |"
  echo "| --- | --- | ---: | ---: | ---: |"
  while IFS='|' read -r name price qty total; do
    case "$name" in
      hourly_total) hourly="$price"; continue ;;
      session_total) session="$price"; continue ;;
      '') continue ;;
    esac
    unit="$(printf '%s\n' "$rows" | awk -F'|' -v n="$name" '$1 == n { print $2; exit }')"
    printf '| %s | %s | %s | %s | %s |\n' \
      "$name" "$unit" "$(printf '$%.7f' "$price")" "$qty" "$(printf '$%.4f' "$total")"
  done <<EOF
$estimate
EOF
  printf '| **Total per hour** | | | | **%s** |\n' "$(printf '$%.4f' "$hourly")"
  echo
  printf '**Total for %s hours: %s**\n' "$SESSION_HOURS" "$(printf '$%.2f' "$session")"
  echo
  echo "- Region: $PRICE_REGION"
  echo "- Prices last verified: $PRICE_LAST_VERIFIED"
  echo "- Usage per hour is a planning assumption (about 60 agent turns per hour) set in PRICE_DEFAULT_USAGE_PER_HOUR in scripts/price-table.sh. Real cost follows real use."
  echo "- The vector store defaults to S3 Vectors (pay per use, included above)."
  ocu="$(printf '%s\n' "$rows" | awk -F'|' '$1 == "opensearch_ocu" { print $3 }')"
  ocu2="$(awk -v p="$ocu" 'BEGIN { printf "%.2f", p * 2 }')"
  echo "- Optional fallback: OpenSearch Serverless (vector_store = \"opensearch_serverless\") adds 2 OCU, about \$$ocu2 per hour (\$$ocu per OCU-hour), whether or not you use it."
  echo "- Security Hub charges are billed outside this stack and continue after teardown."
}

update_file() {
  local target="$1" table tmp tmpdir starts ends

  if [ ! -f "$target" ]; then
    echo "ERROR: file not found: $target" >&2
    return 1
  fi
  starts="$(grep -c -x -F "$START_MARK" "$target")"
  ends="$(grep -c -x -F "$END_MARK" "$target")"
  if [ "$starts" -ne 1 ] || [ "$ends" -ne 1 ]; then
    echo "ERROR: $target must contain exactly one line '$START_MARK' and one line '$END_MARK' (found $starts and $ends). File not modified." >&2
    return 1
  fi
  if [ "$(grep -n -x -F "$START_MARK" "$target" | cut -d: -f1)" -ge "$(grep -n -x -F "$END_MARK" "$target" | cut -d: -f1)" ]; then
    echo "ERROR: $START_MARK must appear before $END_MARK in $target. File not modified." >&2
    return 1
  fi

  table="$(render_table)" || return 1

  # Temp files live next to the target so the final mv is an atomic rename.
  tmpdir="$(cd "$(dirname "$target")" && pwd)"
  tmp="$(mktemp "$tmpdir/.cost_table.XXXXXX")" || return 1
  trap 'rm -f "$tmp" "$tmp.table"' EXIT
  printf '%s\n' "$table" >"$tmp.table"

  # Table goes through a file, not awk -v, so backslashes are preserved.
  if ! awk -v s="$START_MARK" -v e="$END_MARK" -v tf="$tmp.table" '
    $0 == s { print; while ((getline l < tf) > 0) print l; skip = 1; next }
    $0 == e { skip = 0 }
    !skip { print }
  ' "$target" >"$tmp"; then
    echo "ERROR: failed to render $target." >&2
    return 1
  fi

  # Keep the original file permissions, then swap in atomically.
  chmod "$(stat -f '%Lp' "$target" 2>/dev/null || stat -c '%a' "$target")" "$tmp" 2>/dev/null
  mv "$tmp" "$target" || return 1
  rm -f "$tmp.table"
  trap - EXIT
  echo "Updated cost table in $target"
}

main() {
  case "${1:-}" in
    '')
      render_table
      ;;
    --update)
      if [ $# -ne 2 ] || [ -z "$2" ]; then
        usage
        return 2
      fi
      update_file "$2"
      ;;
    -h|--help)
      usage
      ;;
    *)
      usage
      return 2
      ;;
  esac
}

main "$@"
