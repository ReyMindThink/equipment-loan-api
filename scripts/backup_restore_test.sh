#!/usr/bin/env bash
# Data recovery: save a backup of the table to S3, delete a loan on purpose, then
# restore the missing items from the backup. The sandbox denies DynamoDB's own
# backup (CreateBackup) and any direct write to the table from the CLI user, so
# the backup is a Scan exported to the artifact bucket, and the restore is sent
# to the Lambda function with "aws lambda invoke". Set KEEP=1 to keep the S3 file.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck disable=SC1091
source scripts/_common.sh

STAMP="$(date +%Y%m%d%H%M%S)"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="equipment-loan-artifacts-${ACCOUNT_ID}-${REGION}"
KEY="backups/equipment-loans-${STAMP}.json"
WORK="$(mktemp -d)"
DUE="$(date -u -d '+7 days' +%F)"
IDS=()

cleanup() {
  for id in "${IDS[@]}"; do
    curl -s -o /dev/null -X DELETE -H "x-api-key: ${API_KEY}" "${API_URL}/loans/${id}"
  done
  if [ "${KEEP:-0}" != "1" ]; then
    aws s3 rm "s3://${BUCKET}/${KEY}" >/dev/null 2>&1
    echo "cleanup done: backup file removed from S3"
  else
    echo "KEEP=1: s3://${BUCKET}/${KEY} was kept"
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

step "1. Create two loans"
kapi POST /loans "{\"equipment_name\":\"backup-A-${STAMP}\",\"borrower_name\":\"Uji Backup\",\"due_date\":\"${DUE}\"}"
expect 201 "create loan A"
ID_A="$(echo "$BODY" | jq -r .loan_id)"; IDS+=("$ID_A")
kapi POST /loans "{\"equipment_name\":\"backup-B-${STAMP}\",\"borrower_name\":\"Uji Backup\",\"due_date\":\"${DUE}\"}"
expect 201 "create loan B"
ID_B="$(echo "$BODY" | jq -r .loan_id)"; IDS+=("$ID_B")

step "2. Back up the table to S3"
aws dynamodb scan --table-name "$TABLE" --output json > "$WORK/backup.json"
echo "items in the backup: $(jq '.Items | length' "$WORK/backup.json")"
check "backup contains both test loans" jq -e --arg a "backup-A-${STAMP}" --arg b "backup-B-${STAMP}" \
  '[.Items[].equipment_name.S] | (index($a) != null) and (index($b) != null)' "$WORK/backup.json"
aws s3 cp "$WORK/backup.json" "s3://${BUCKET}/${KEY}" --only-show-errors
check "backup file is in S3" aws s3api head-object --bucket "$BUCKET" --key "$KEY"
echo "s3://${BUCKET}/${KEY}" | sed "s/${ACCOUNT_ID}/<ACCOUNT_ID>/"

step "3. Disaster: loan A is deleted by mistake"
kapi DELETE "/loans/${ID_A}"
expect 200 "delete loan A"
kapi GET "/loans/${ID_A}"
expect 404 "loan A is gone"

step "4. Restore from the backup through the Lambda function (existing items are skipped)"
aws s3 cp "s3://${BUCKET}/${KEY}" "$WORK/restore.json" --only-show-errors
jq -c '{action: "restore", items: (.Items | map(map_values(.S // .N)))}' "$WORK/restore.json" > "$WORK/payload.json"
echo "invoke status: $(aws lambda invoke --function-name "$FUNCTION" --cli-binary-format raw-in-base64-out \
  --payload "file://$WORK/payload.json" --query StatusCode --output text "$WORK/result.json")"
echo "function answer: $(cat "$WORK/result.json")"
RESTORED="$(jq -r '.restored // 0' "$WORK/result.json")"
SKIPPED="$(jq -r '.skipped // 0' "$WORK/result.json")"
check "loan A was restored" test "$RESTORED" -ge 1
check "loan B was left alone" test "$SKIPPED" -ge 1

step "5. Loan A is back in the live API"
kapi GET "/loans/${ID_A}"
expect 200 "read loan A"
check "same data as before the deletion" jq -e --arg n "backup-A-${STAMP}" '.equipment_name == $n' <<<"$BODY"
kapi GET "/loans/${ID_B}"
expect 200 "loan B was never affected"

finish
