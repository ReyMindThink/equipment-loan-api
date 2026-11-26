#!/usr/bin/env bash
# Remove everything created by deploy.sh (keeps the Learner Lab budget clean).
set -euo pipefail
cd "$(dirname "$0")/.."
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
export AWS_DEFAULT_REGION="$REGION"
STACK="${STACK_NAME:-equipment-loan-stack}"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="equipment-loan-artifacts-${ACCOUNT_ID}-${REGION}"

echo "==> Deleting stack ${STACK}"
aws cloudformation delete-stack --stack-name "$STACK"
aws cloudformation wait stack-delete-complete --stack-name "$STACK"

echo "==> Emptying and deleting bucket ${BUCKET}"
aws s3 rm "s3://${BUCKET}" --recursive >/dev/null 2>&1 || true
aws s3api delete-bucket --bucket "$BUCKET" 2>/dev/null || true

rm -f .env.deploy packaged.yaml
echo "Teardown complete."
