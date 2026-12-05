# Helper functions shared by the test scripts. Source this file from the repo root.
# shellcheck disable=SC1091
source .env.deploy
command -v jq >/dev/null || { echo "jq is required (sudo yum install -y jq)"; exit 2; }

REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
export AWS_DEFAULT_REGION="$REGION"
FUNCTION="equipment-loan-handler"
TABLE="EquipmentLoans"
LOG_GROUP="/aws/lambda/${FUNCTION}"

FAILED=0
STATUS=""
BODY=""

step() { printf '\n### %s\n' "$*"; }

# api <METHOD> <path> <json-body or ""> [extra curl options]
# Sets STATUS and BODY. No API key is sent unless the caller adds one.
api() {
  local method="$1" path="$2" data="$3" out
  shift 3
  local args=(-s -m 20 -w '\n%{http_code}' -X "$method")
  if [ -n "$data" ]; then
    args+=(-H 'Content-Type: application/json' -d "$data")
  fi
  out="$(curl "${args[@]}" "$@" "${API_URL}${path}")"
  STATUS="${out##*$'\n'}"
  BODY="${out%$'\n'*}"
}

# kapi <METHOD> <path> [json-body]: same as api, with the valid API key
kapi() { api "$1" "$2" "${3:-}" -H "x-api-key: ${API_KEY}"; }

# expect "<status> [status...]" "<label>": compares STATUS with the expected value(s)
expect() {
  local mark="FAIL" s
  for s in $1; do
    if [ "$STATUS" = "$s" ]; then mark="PASS"; fi
  done
  if [ "$mark" = "FAIL" ]; then FAILED=1; fi
  printf '[%s] %s -> HTTP %s (expected %s)\n' "$mark" "$2" "$STATUS" "$1"
  echo "      $(echo "$BODY" | jq -c . 2>/dev/null || echo "$BODY")"
}

# check "<label>" <command...>: PASS when the command exits with 0
check() {
  local label="$1" mark="PASS"
  shift
  if ! "$@" >/dev/null 2>&1; then mark="FAIL"; FAILED=1; fi
  printf '[%s] %s\n' "$mark" "$label"
}

# Current environment variables of the function, as a JSON object
current_env() {
  aws lambda get-function-configuration --function-name "$FUNCTION" \
    --query 'Environment.Variables' --output json
}

# set_env '<json object>': replaces the function's environment and waits for the update
set_env() {
  aws lambda update-function-configuration --function-name "$FUNCTION" \
    --environment "$(jq -c '{Variables: .}' <<<"$1")" >/dev/null &&
    aws lambda wait function-updated --function-name "$FUNCTION" &&
    sleep 5 # give requests time to move to the new execution environment
}

finish() {
  echo
  if [ "$FAILED" -eq 0 ]; then
    echo "ALL CHECKS PASSED"
  else
    echo "SOME CHECKS FAILED"
    exit 1
  fi
}
