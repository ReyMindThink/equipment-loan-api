#!/usr/bin/env bash
# Persistence test: data written through the API must survive a new Lambda
# execution environment and must exist in DynamoDB itself. Run after deploy.sh.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck disable=SC1091
source scripts/_common.sh

ORIG_ENV="$(current_env)"
restore_env() { set_env "$ORIG_ENV" >/dev/null 2>&1; }
trap restore_env EXIT

DUE="$(date -u -d '+7 days' +%F)"
MARK="persist-$(date +%s)"

step "1. Write a loan through the API"
kapi POST /loans "{\"equipment_name\":\"${MARK}\",\"borrower_name\":\"Uji Persistensi\",\"due_date\":\"${DUE}\",\"notes\":\"dibuat sebelum cold start\"}"
expect 201 "create loan"
ID="$(echo "$BODY" | jq -r .loan_id)"
CREATED_AT="$(echo "$BODY" | jq -r .created_at)"
echo "loan_id=${ID}"

step "2. Read the same item directly from DynamoDB (bypassing Lambda)"
ITEM="$(aws dynamodb get-item --table-name "$TABLE" --key "{\"loan_id\":{\"S\":\"${ID}\"}}" \
  --query 'Item.{loan_id:loan_id.S,equipment_name:equipment_name.S,status:status.S,created_at:created_at.S}' \
  --output json)"
echo "$ITEM" | jq .
check "item exists in the table" jq -e --arg n "$MARK" '.equipment_name == $n' <<<"$ITEM"

step "3. Force a new Lambda execution environment"
START_MS="$(($(date +%s) * 1000))"
set_env "$(jq -c --arg n "$(date +%s)" '. + {COLD_START_NONCE: $n}' <<<"$ORIG_ENV")"
echo "function configuration updated, old execution environments are discarded"

step "4. Read the loan again through the API"
kapi GET "/loans/${ID}"
expect 200 "read loan after the restart"
check "same equipment_name" jq -e --arg n "$MARK" '.equipment_name == $n' <<<"$BODY"
check "same created_at" jq -e --arg t "$CREATED_AT" '.created_at == $t' <<<"$BODY"

step "5. Evidence of the cold start in CloudWatch Logs"
sleep 8
COLD="$(aws logs filter-log-events --log-group-name "$LOG_GROUP" --start-time "$START_MS" \
  --filter-pattern '"Init Duration"' --query 'length(events)' --output text 2>/dev/null || echo 0)"
echo "REPORT lines with 'Init Duration' since the restart: ${COLD}"

step "6. The item is still listed"
kapi GET "/loans?limit=100"
expect 200 "list loans"
check "list contains the loan" jq -e --arg id "$ID" '.items | map(.loan_id) | index($id) != null' <<<"$BODY"

step "Cleanup"
kapi DELETE "/loans/${ID}"
expect 200 "delete test loan"

finish
