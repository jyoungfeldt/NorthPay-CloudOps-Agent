# shellcheck shell=bash
# Price_Table: reference prices (data only, no logic).
# Sourced by scripts/lib/common.sh and scripts/render_readme_cost_table.sh.
# Bash 3.2 compatible: parallel indexed arrays, no associative arrays.
# Row i of PRICE_NAME, PRICE_UNIT and PRICE_USD describe the same component.
#
# Sibling copy: northpay-eks-platform/scripts/price-table.sh (forked from it).
# Copied from sibling on: 2026-12-04. Rows below are adapted to the agent.
# The EKS repo copy is authoritative for the shared file layout; prices are
# maintained per repository.
#
# How np_estimate_cost uses this table: it multiplies price * quantity and
# treats the sum as a PER-HOUR figure (session_total = hourly_total * hours).
# That fits only rows priced per hour. The agent's main costs are per request,
# so every per-request row below is priced per unit (per 1K tokens, per 1K
# state transitions, ...) and the caller passes the EXPECTED UNITS PER HOUR as
# the quantity, e.g. NP_ENABLED_COMPONENTS="bedrock_nova_lite_input_1k:300 ...".
# PRICE_DEFAULT_USAGE_PER_HOUR holds those quantities: a configurable
# per-session usage line, one "name:units_per_hour" entry per row, which
# launch.sh appends to NP_ENABLED_COMPONENTS and the user may override.
# Unit counts are planning assumptions (about 60 agent turns per hour), not
# measurements.
#
# NOTE: agent rows (everything except opensearch_ocu) are from AWS list prices
# for us-east-2 and have not been re-checked against the live pricing pages
# since the copy. Re-verify before publishing the README cost table (10.10).
PRICE_REGION="us-east-2"
PRICE_LAST_VERIFIED="2026-12-03"
PRICE_NAME=(
  "bedrock_nova_lite_input_1k"
  "bedrock_nova_lite_output_1k"
  "s3_vectors_storage_gb"
  "s3_vectors_query_1k"
  "step_functions_1k_transitions"
  "dynamodb_wru_1k"
  "dynamodb_rru_1k"
  "lambda_requests_1k"
  "lambda_gb_second"
  "opensearch_ocu"
)
PRICE_UNIT=(
  "1K-input-tokens"
  "1K-output-tokens"
  "GB-hour"
  "1K-queries"
  "1K-state-transitions"
  "1K-write-request-units"
  "1K-read-request-units"
  "1K-requests"
  "GB-second"
  "OCU-hour"
)
PRICE_USD=(
  "0.00006"
  "0.00024"
  "0.0000822"
  "0.0025"
  "0.025"
  "0.000625"
  "0.000125"
  "0.0002"
  "0.0000166667"
  "0.24"
)
# Expected units per hour for a typical interactive session. Only
# opensearch_ocu is a true hourly row (the optional fallback vector store,
# 2 OCU minimum, added by launch.sh only when vector_store=opensearch_serverless).
PRICE_DEFAULT_USAGE_PER_HOUR="bedrock_nova_lite_input_1k:300 bedrock_nova_lite_output_1k:60 s3_vectors_storage_gb:1 s3_vectors_query_1k:0.1 step_functions_1k_transitions:0.5 dynamodb_wru_1k:1 dynamodb_rru_1k:2 lambda_requests_1k:0.5 lambda_gb_second:200"
