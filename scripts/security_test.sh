#!/usr/bin/env bash
# Security tests against the deployed API: authentication, input handling,
# transport, and secrets. Run after deploy.sh.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck disable=SC1091
source scripts/_common.sh

DUE="$(date -u -d '+7 days' +%F)"
GOOD="{\"equipment_name\":\"Multimeter\",\"borrower_name\":\"Uji Keamanan\",\"due_date\":\"${DUE}\"}"
CREATED=()

step "1. Authentication (x-api-key)"
api GET /loans ""
expect 403 "no key"
check "body does not reveal why" jq -e '.error == "Forbidden"' <<<"$BODY"
api GET /loans "" -H "x-api-key: wrong-key-1234567890"
expect 403 "wrong key"
api GET /loans "" -H "x-api-key;"
expect 403 "empty key"
api GET "/loans?x-api-key=${API_KEY}" ""
expect 403 "key in query string instead of header"
api GET /loans "" -H "Authorization: Bearer ${API_KEY}"
expect 403 "key in Authorization header"
api POST /loans "$GOOD"
expect 403 "POST without key"
api DELETE /loans/00000000-0000-4000-8000-000000000000 ""
expect 403 "DELETE without key"
kapi GET /loans
expect 200 "valid key (control)"

step "2. Input handling"
kapi POST /loans "{\"equipment_name\":\"'; DROP TABLE EquipmentLoans; --\",\"borrower_name\":\"x\",\"due_date\":\"${DUE}\"}"
expect 201 "injection string is stored as plain text"
check "value returned unchanged" jq -e '.equipment_name == "'"'"'; DROP TABLE EquipmentLoans; --"' <<<"$BODY"
CREATED+=("$(echo "$BODY" | jq -r .loan_id)")
kapi GET /loans
expect 200 "table still works after the injection attempt"

kapi POST /loans "{\"equipment_name\":\"<script>alert(1)</script>\",\"borrower_name\":\"x\",\"due_date\":\"${DUE}\"}"
expect 201 "script tag is stored as plain text"
XSS_ID="$(echo "$BODY" | jq -r .loan_id)"
CREATED+=("$XSS_ID")
HEADERS="$(curl -s -D - -o /dev/null -H "x-api-key: ${API_KEY}" "${API_URL}/loans/${XSS_ID}" | tr -d '\r')"
check "Content-Type is application/json" grep -qi '^content-type: application/json' <<<"$HEADERS"
check "X-Content-Type-Options: nosniff" grep -qi '^x-content-type-options: nosniff' <<<"$HEADERS"
check "Cache-Control: no-store" grep -qi '^cache-control: no-store' <<<"$HEADERS"

LONG="$(printf 'a%.0s' $(seq 1 101))"
kapi POST /loans "{\"equipment_name\":\"${LONG}\",\"borrower_name\":\"x\",\"due_date\":\"${DUE}\"}"
expect 400 "equipment_name longer than 100 characters"
kapi POST /loans "{\"equipment_name\":\"x\",\"borrower_name\":\"x\",\"due_date\":\"${DUE}\",\"status\":\"RETURNED\"}"
expect 400 "client tries to set a server-controlled field (status)"
kapi POST /loans "{\"equipment_name\":\"x\",\"borrower_name\":\"x\",\"due_date\":\"${DUE}\",\"loan_id\":\"custom\"}"
expect 400 "client tries to choose its own loan_id"
kapi POST /loans '{"equipment_name": "x",'
expect 400 "malformed JSON"
kapi POST /loans '[1,2,3]'
expect 400 "JSON array instead of object"
kapi POST /loans "{\"equipment_name\":\"x\",\"borrower_name\":\"x\",\"due_date\":\"2026-02-30\"}"
expect 400 "impossible calendar date"
kapi GET "/loans?status=HACKED"
expect 400 "unknown status filter"
kapi GET "/loans?limit=-1"
expect 400 "negative limit"
kapi GET "/loans/..%2F..%2Fetc%2Fpasswd"
expect "400 404" "path traversal in loan_id"
kapi PATCH /loans/00000000-0000-4000-8000-000000000000
expect 404 "unsupported method"

step "3. Transport"
HOST="${API_URL#https://}"
HOST="${HOST%%/*}"
CODE="$(curl -s -m 8 -o /dev/null -w '%{http_code}' "http://${HOST}/loans" || true)"
STATUS="$CODE"
BODY=""
expect 000 "plain HTTP is not served (Function URLs are HTTPS only)"
echo "TLS: $(curl -sv -m 10 -o /dev/null -H "x-api-key: ${API_KEY}" "${API_URL}/loans" 2>&1 | grep -m1 'SSL connection using' | sed 's/^\* *//')"

step "4. Secrets and configuration"
check ".env.deploy is not tracked by git" bash -c '! git ls-files --error-unmatch .env.deploy'
check "no AWS access keys in tracked files" bash -c '! git grep -nIE "AKIA[0-9A-Z]{16}|aws_secret_access_ke[y]"'
check "deployed API key is not in tracked files" bash -c '! git grep -qIF -- "$0"' "$API_KEY"
PARAM="$(aws cloudformation describe-stacks --stack-name "${STACK_NAME:-equipment-loan-stack}" \
  --query "Stacks[0].Parameters[?ParameterKey=='ApiKey'].ParameterValue" --output text)"
echo "CloudFormation shows the ApiKey parameter as: ${PARAM}"
check "ApiKey parameter is masked (NoEcho)" test "$PARAM" = "****"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="equipment-loan-artifacts-${ACCOUNT_ID}-${REGION}"
PAB="$(aws s3api get-public-access-block --bucket "$BUCKET" \
  --query PublicAccessBlockConfiguration --output json 2>/dev/null || echo '{}')"
check "artifact bucket blocks all public access" jq -e 'length == 4 and all(.[]; . == true)' <<<"$PAB"
echo "DynamoDB SSEDescription: $(aws dynamodb describe-table --table-name "$TABLE" \
  --query 'Table.SSEDescription' --output text) (None = default AWS-owned key, still encrypted at rest)"

step "Cleanup of test data"
for id in "${CREATED[@]}"; do
  kapi DELETE "/loans/${id}"
  expect 200 "delete ${id}"
done

finish
