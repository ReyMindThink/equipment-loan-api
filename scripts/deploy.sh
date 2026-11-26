#!/usr/bin/env bash
# Deploy the Equipment Loan API to the current AWS account (AWS Academy Learner Lab).
# Run from AWS CloudShell (or any shell with Learner Lab credentials):  ./scripts/deploy.sh
set -euo pipefail
cd "$(dirname "$0")/.."

REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
STACK="${STACK_NAME:-equipment-loan-stack}"
export AWS_DEFAULT_REGION="$REGION"

echo "==> [1/6] Verifying credentials"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
echo "    account=${ACCOUNT_ID} region=${REGION}"
# Learner Lab forbids creating IAM roles, so the pre-provisioned LabRole is reused.
LAB_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/LabRole"

echo "==> [2/6] Preparing S3 artifact bucket"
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

echo "==> [3/6] Validating and packaging template"
aws cloudformation validate-template --template-body file://template.yaml >/dev/null
aws cloudformation package --template-file template.yaml \
  --s3-bucket "$BUCKET" --output-template-file packaged.yaml >/dev/null

echo "==> [4/6] Deploying stack ${STACK}"
aws cloudformation deploy --template-file packaged.yaml --stack-name "$STACK" \
  --parameter-overrides "LabRoleArn=${LAB_ROLE_ARN}" \
  --role-arn "$LAB_ROLE_ARN" \
  --no-fail-on-empty-changeset

out() {
  aws cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}
API_URL="$(out ApiUrl)"
REST_API_ID="$(out RestApiId)"
KEY_ID="$(out ApiKeyId)"

echo "==> [5/6] Re-deploying API stage (picks up method changes on re-runs)"
aws apigateway create-deployment --rest-api-id "$REST_API_ID" --stage-name prod \
  --description "deploy.sh $(date -u +%FT%TZ)" >/dev/null

echo "==> [6/6] Saving connection details to .env.deploy (git-ignored)"
API_KEY="$(aws apigateway get-api-key --api-key "$KEY_ID" --include-value \
  --query value --output text)"
umask 077
cat > .env.deploy <<ENV
API_URL=${API_URL}
API_KEY=${API_KEY}
ENV

echo
echo "Deployed.  API_URL=${API_URL}"
echo "           API_KEY=${API_KEY:0:4}**************** (full value in .env.deploy)"
echo "Next: ./scripts/connectivity_check.sh  &&  ./scripts/smoke_test.sh"
