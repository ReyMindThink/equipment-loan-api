#!/usr/bin/env bash
# Failure and recovery: break the link between Lambda and its table, check that
# the API fails safely, then restore the configuration and check that the data
# is still there. Run after deploy.sh.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck disable=SC1091
source scripts/_common.sh

ORIG_ENV="$(current_env)"
restore_env() { set_env "$ORIG_ENV" >/dev/null 2>&1; }
trap restore_env EXIT

DUE="$(date -u -d '+7 days' +%F)"
MARK="recovery-$(date +%s)"

step "1. Healthy system: create a loan"
kapi POST /loans "{\"equipment_name\":\"${MARK}\",\"borrower_name\":\"Uji Pemulihan\",\"due_date\":\"${DUE}\"}"
expect 201 "create loan"
ID="$(echo "$BODY" | jq -r .loan_id)"
echo "loan_id=${ID}"

step "2. Failure: Lambda is pointed at a table that does not exist"
START_MS="$(($(date +%s) * 1000))"
set_env "$(jq -c '.TABLE_NAME = "EquipmentLoans-missing"' <<<"$ORIG_ENV")"
kapi GET "/loans/${ID}"
expect 500 "read loan while the table is unreachable"
check "client only sees a generic message" jq -e '.error == "Internal server error."' <<<"$BODY"
kapi GET /loans
expect 500 "list loans while the table is unreachable"
api GET /loans ""
expect 403 "authentication still works during the failure"

step "3. The failure is visible in CloudWatch Logs"
FOUND=0
for _ in 1 2 3 4; do
  sleep 5
  FOUND="$(aws logs filter-log-events --log-group-name "$LOG_GROUP" --start-time "$START_MS" \
    --filter-pattern ResourceNotFoundException --query 'length(events)' --output text 2>/dev/null || echo 0)"
  [ "$FOUND" != "0" ] && break
done
echo "log events with ResourceNotFoundException: ${FOUND}"
check "error was logged" test "$FOUND" != "0"
aws logs filter-log-events --log-group-name "$LOG_GROUP" --start-time "$START_MS" \
  --filter-pattern ResourceNotFoundException --max-items 1 \
  --query 'events[0].message' --output text | cut -c1-300

step "4. Recovery: restore the original configuration"
set_env "$ORIG_ENV"
echo "environment restored"
kapi GET "/loans/${ID}"
expect 200 "read the same loan after recovery"
check "data was not lost" jq -e --arg n "$MARK" '.equipment_name == $n' <<<"$BODY"

step "Cleanup"
kapi DELETE "/loans/${ID}"
expect 200 "delete test loan"

finish
