#!/usr/bin/env bash
# Checks the deployed stack: identity, resources, and the API with and without a key.
set -uo pipefail
cd "$(dirname "$0")/.."
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
export AWS_DEFAULT_REGION="$REGION"
STACK="${STACK_NAME:-equipment-loan-stack}"
# shellcheck disable=SC1091
source .env.deploy

step() { printf '\n### %s\n' "$*"; }

step "1. Caller identity"
aws sts get-caller-identity --output table

step "2. CloudFormation stack status"
aws cloudformation describe-stacks --stack-name "$STACK" \
  --query 'Stacks[0].{Stack:StackName,Status:StackStatus,Created:CreationTime}' --output table

step "3. DynamoDB table"
aws dynamodb describe-table --table-name EquipmentLoans \
  --query 'Table.{Name:TableName,Status:TableStatus,Billing:BillingModeSummary.BillingMode,Key:KeySchema[0].AttributeName}' \
  --output table

step "4. Lambda function (role should be LabRole)"
aws lambda get-function-configuration --function-name equipment-loan-handler \
  --query '{Name:FunctionName,Runtime:Runtime,Memory:MemorySize,Timeout:Timeout,State:State,Role:Role}' \
  --output table

step "5. Lambda Function URL"
aws lambda get-function-url-config --function-name equipment-loan-handler \
  --query '{Url:FunctionUrl,AuthType:AuthType}' --output table

step "6. Request without API key (expect HTTP 403)"
curl -s -w "\nHTTP %{http_code}\n" "${API_URL}/loans"

step "7. Request with API key (expect HTTP 200)"
curl -s -w "\nHTTP %{http_code}\n" -H "x-api-key: ${API_KEY}" "${API_URL}/loans"
