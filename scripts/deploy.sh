#!/usr/bin/env bash
# Deploy the Equipment Loan API to the current AWS account (AWS Academy sandbox).
# Run from AWS CloudShell (or any shell with the lab credentials):  ./scripts/deploy.sh
set -euo pipefail
cd "$(dirname "$0")/.."

REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
STACK="${STACK_NAME:-equipment-loan-stack}"
export AWS_DEFAULT_REGION="$REGION"

echo "==> [1/5] Verifying credentials"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
echo "    account=${ACCOUNT_ID} region=${REGION}"
# The lab forbids creating IAM roles, so the pre-provisioned LabRole is reused.
LAB_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/LabRole"

echo "==> [2/5] Preparing S3 artifact bucket"
BUCKET="equipment-loan-artifacts-${ACCOUNT_ID}-${REGION}"
if ! aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  if [ "$REGION" = "us-east-1" ]; then
    aws s3api create-bucket --bucket "$BUCKET" >/dev/null
  else
    aws s3api create-bucket --bucket "$BUCKET" \
      --create-bucket-configuration "LocationConstraint=${REGION}" >/dev/null
  fi
  aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
fi
echo "    bucket=${BUCKET}"

echo "==> [3/5] Validating and packaging template"
aws cloudformation validate-template --template-body file://template.yaml >/dev/null
aws cloudformation package --template-file template.yaml \
  --s3-bucket "$BUCKET" --output-template-file packaged.yaml >/dev/null

# Re-use the previous key on re-runs so existing clients keep working.
if [ -f .env.deploy ]; then
  # shellcheck disable=SC1091
  source .env.deploy
fi
API_KEY="${API_KEY:-$(python3 -c 'import secrets; print(secrets.token_hex(16))')}"

echo "==> [4/5] Deploying stack ${STACK}"
aws cloudformation deploy --template-file packaged.yaml --stack-name "$STACK" \
  --parameter-overrides "LabRoleArn=${LAB_ROLE_ARN}" "ApiKey=${API_KEY}" \
  --role-arn "$LAB_ROLE_ARN" \
  --no-fail-on-empty-changeset

echo "==> [5/5] Saving connection details to .env.deploy (git-ignored)"
FUNCTION_URL="$(aws cloudformation describe-stacks --stack-name "$STACK" \
  --query "Stacks[0].Outputs[?OutputKey=='FunctionUrl'].OutputValue" --output text)"
API_URL="${FUNCTION_URL%/}"
umask 077
cat > .env.deploy <<ENV
API_URL=${API_URL}
API_KEY=${API_KEY}
ENV

echo
echo "Deployed.  API_URL=${API_URL}"
echo "           API_KEY=${API_KEY:0:4}**************** (full value in .env.deploy)"
echo "Next: ./scripts/connectivity_check.sh  &&  ./scripts/smoke_test.sh"
