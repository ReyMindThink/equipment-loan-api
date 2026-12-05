#!/usr/bin/env bash
# Data recovery: back up the table, delete a loan on purpose, restore the backup
# into a separate table and copy the lost loan back. Takes about 5-10 minutes
# because DynamoDB restores are slow. Set KEEP=1 to keep the backup and the
# restored table (for screenshots); delete them yourself afterwards.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck disable=SC1091
source scripts/_common.sh

STAMP="$(date +%Y%m%d%H%M%S)"
BACKUP_NAME="equipment-loans-${STAMP}"
RESTORED="${TABLE}-restored-${STAMP}"
DUE="$(date -u -d '+7 days' +%F)"
BACKUP_ARN=""
IDS=()

cleanup() {
  for id in "${IDS[@]}"; do
    curl -s -o /dev/null -X DELETE -H "x-api-key: ${API_KEY}" "${API_URL}/loans/${id}"
  done
  if [ "${KEEP:-0}" != "1" ]; then
    aws dynamodb delete-table --table-name "$RESTORED" >/dev/null 2>&1
    [ -n "$BACKUP_ARN" ] && aws dynamodb delete-backup --backup-arn "$BACKUP_ARN" >/dev/null 2>&1
    echo "cleanup done: restored table and backup removed"
  else
    echo "KEEP=1: table ${RESTORED} and backup ${BACKUP_NAME} were kept"
  fi
}
trap cleanup EXIT

step "1. Create two loans"
kapi POST /loans "{\"equipment_name\":\"backup-A-${STAMP}\",\"borrower_name\":\"Uji Backup\",\"due_date\":\"${DUE}\"}"
expect 201 "create loan A"
ID_A="$(echo "$BODY" | jq -r .loan_id)"; IDS+=("$ID_A")
kapi POST /loans "{\"equipment_name\":\"backup-B-${STAMP}\",\"borrower_name\":\"Uji Backup\",\"due_date\":\"${DUE}\"}"
expect 201 "create loan B"
ID_B="$(echo "$BODY" | jq -r .loan_id)"; IDS+=("$ID_B")

step "2. Take an on-demand backup of the table"
BACKUP_ARN="$(aws dynamodb create-backup --table-name "$TABLE" --backup-name "$BACKUP_NAME" \
  --query BackupDetails.BackupArn --output text 2>&1)"
if [[ "$BACKUP_ARN" != arn:* ]]; then
  echo "Backup is not allowed in this account: ${BACKUP_ARN}"
  BACKUP_ARN=""
  exit 3
fi
for _ in $(seq 1 60); do
  STATE="$(aws dynamodb describe-backup --backup-arn "$BACKUP_ARN" \
    --query BackupDescription.BackupDetails.BackupStatus --output text)"
  [ "$STATE" = "AVAILABLE" ] && break
  sleep 5
done
check "backup is AVAILABLE" test "$STATE" = "AVAILABLE"

step "3. Disaster: loan A is deleted by mistake"
kapi DELETE "/loans/${ID_A}"
expect 200 "delete loan A"
kapi GET "/loans/${ID_A}"
expect 404 "loan A is gone"

step "4. Restore the backup into a new table (this is the slow part)"
aws dynamodb restore-table-from-backup --target-table-name "$RESTORED" --backup-arn "$BACKUP_ARN" \
  --query TableDescription.TableStatus --output text
aws dynamodb wait table-exists --table-name "$RESTORED"
for _ in $(seq 1 120); do
  STATE="$(aws dynamodb describe-table --table-name "$RESTORED" --query Table.TableStatus --output text)"
  [ "$STATE" = "ACTIVE" ] && break
  sleep 10
done
check "restored table is ACTIVE" test "$STATE" = "ACTIVE"

step "5. Find loan A in the restored table and copy it back"
ITEM="$(aws dynamodb get-item --table-name "$RESTORED" --key "{\"loan_id\":{\"S\":\"${ID_A}\"}}" \
  --query Item --output json)"
check "loan A exists in the restored table" jq -e --arg n "backup-A-${STAMP}" '.equipment_name.S == $n' <<<"$ITEM"
aws dynamodb put-item --table-name "$TABLE" --item "$ITEM"

step "6. Loan A is back in the live API"
kapi GET "/loans/${ID_A}"
expect 200 "read loan A"
check "same data as before the deletion" jq -e --arg n "backup-A-${STAMP}" '.equipment_name == $n' <<<"$BODY"
kapi GET "/loans/${ID_B}"
expect 200 "loan B was never affected"

finish
