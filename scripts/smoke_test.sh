#!/usr/bin/env bash
# End-to-end CRUD test against the deployed API.
# Prints PASS/FAIL per call and exits non-zero if any status differs from the expectation.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck disable=SC1091
source .env.deploy
command -v jq >/dev/null || { echo "jq is required (sudo yum install -y jq)"; exit 2; }

FAILED=0
BODY=""

# call <expected-status> <METHOD> <path> [json-body]   (sets $BODY)
call() {
  local expected="$1" method="$2" path="$3" data="${4:-}" out status mark
  if [ -n "$data" ]; then
    out="$(curl -s -w '\n%{http_code}' -X "$method" -H "x-api-key: ${API_KEY}" \
      -H 'Content-Type: application/json' -d "$data" "${API_URL}${path}")"
  else
    out="$(curl -s -w '\n%{http_code}' -X "$method" -H "x-api-key: ${API_KEY}" \
      "${API_URL}${path}")"
  fi
  status="${out##*$'\n'}"
  BODY="${out%$'\n'*}"
  mark="PASS"
  if [ "$status" != "$expected" ]; then mark="FAIL"; FAILED=1; fi
  printf '[%s] %-6s %-50s -> %s (expected %s)\n' "$mark" "$method" "$path" "$status" "$expected"
  echo "$BODY" | jq . 2>/dev/null || echo "$BODY"
  echo
}

DUE="$(date -u -d '+7 days' +%F)"

echo "=== CREATE ==="
call 201 POST /loans "{\"equipment_name\":\"Oscilloscope Rigol DS1054Z\",\"borrower_name\":\"Rasyid\",\"due_date\":\"${DUE}\",\"notes\":\"Praktikum IoT\"}"
ID="$(echo "$BODY" | jq -r .loan_id)"

echo "=== READ one ===";                        call 200 GET "/loans/${ID}"
echo "=== READ list (status filter) ===";       call 200 GET "/loans?status=BORROWED"
echo "=== UPDATE (mark as returned) ===";       call 200 PUT "/loans/${ID}" '{"status":"RETURNED"}'
echo "=== Negative: invalid payload ===";       call 400 POST /loans '{"equipment_name":"","borrower_name":"x","due_date":"2000-01-01"}'
echo "=== Negative: malformed id ===";          call 400 GET /loans/not-a-uuid
echo "=== DELETE ===";                          call 200 DELETE "/loans/${ID}"
echo "=== READ after delete (expect 404) ==="; call 404 GET "/loans/${ID}"

if [ "$FAILED" -eq 0 ]; then
  echo "ALL CHECKS PASSED"
else
  echo "SOME CHECKS FAILED"
  exit 1
fi
