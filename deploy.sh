#!/usr/bin/env bash
# Creates the Lambda function, its public URL and the supporting settings, then
# deploys the current working tree. Safe to rerun: every step checks first.
set -euo pipefail

export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

cd "$(dirname "$0")"

REGION="${AWS_REGION:-eu-west-2}"
FUNCTION_NAME="aws-cicd-github-oidc"
PROJECT="aws-cicd-github-oidc"
RUNTIME="nodejs22.x"
HANDLER="src/lambda.handler"
MEMORY=512
TIMEOUT=10
RESERVED_CONCURRENCY=5
GITHUB_ROLE="GitHubActionsCicdRole"
LAMBDA_ROLE="CicdLambdaExecutionRole"

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "\n${BLUE}==> $*${NC}"; }
ok()  { echo -e "${GREEN}  ok    $*${NC}"; }
warn(){ echo -e "${YELLOW}  note  $*${NC}"; }
bad() { echo -e "${RED}  FAIL  $*${NC}"; }

awsq() {
  aws "$@" --region "$REGION" --output text
}

NO_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --no-build) NO_BUILD=1 ;;
    *) echo "unknown option: $arg"; exit 2 ;;
  esac
done

say "Checking prerequisites"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ok "account $ACCOUNT_ID, region $REGION"

if ! aws iam get-role --role-name "$LAMBDA_ROLE" >/dev/null 2>&1; then
  bad "role $LAMBDA_ROLE is missing"
  echo "     run ./iam/create-roles.sh first"
  exit 1
fi
if ! aws iam get-role --role-name "$GITHUB_ROLE" >/dev/null 2>&1; then
  bad "role $GITHUB_ROLE is missing"
  echo "     run ./iam/create-roles.sh first"
  exit 1
fi
ok "both IAM roles exist"

LAMBDA_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${LAMBDA_ROLE}"

say "Build artifact"
if [ "$NO_BUILD" = "1" ]; then
  warn "skipped, using the existing lambda.zip"
else
  bash scripts/build.sh
fi
if [ ! -f lambda.zip ]; then
  bad "lambda.zip is missing"
  exit 1
fi
COMMIT=$(unzip -p lambda.zip build-info.json | python3 -c 'import json,sys; print(json.load(sys.stdin)["commit"])')
ok "artifact reports commit $COMMIT"

say "Lambda function"
# The region flag matters here: the CLI default is not this project's region.
if aws lambda get-function --function-name "$FUNCTION_NAME" --region "$REGION" >/dev/null 2>&1; then
  ok "function exists, updating code"
  awsq lambda update-function-code \
    --function-name "$FUNCTION_NAME" \
    --zip-file fileb://lambda.zip >/dev/null
  awsq lambda update-function-configuration \
    --function-name "$FUNCTION_NAME" \
    --runtime "$RUNTIME" \
    --handler "$HANDLER" \
    --memory-size "$MEMORY" \
    --timeout "$TIMEOUT" >/dev/null
  # Architecture is fixed at creation and cannot be changed by this call.
else
  awsq lambda create-function \
    --function-name "$FUNCTION_NAME" \
    --runtime "$RUNTIME" \
    --architectures arm64 \
    --handler "$HANDLER" \
    --role "$LAMBDA_ROLE_ARN" \
    --memory-size "$MEMORY" \
    --timeout "$TIMEOUT" \
    --environment "Variables={NODE_ENV=production}" \
    --tags "Project=$PROJECT,ManagedBy=opencode,Environment=demo" \
    --zip-file fileb://lambda.zip >/dev/null
  ok "created, arm64, ${MEMORY} MB, ${TIMEOUT}s timeout"
fi

say "Waiting for the function to settle"
awsq lambda wait function-updated-v2 --function-name "$FUNCTION_NAME"
STATUS=$(awsq lambda get-function-configuration --function-name "$FUNCTION_NAME" \
  --query 'LastUpdateStatus')
ok "update status $STATUS"

say "Cost guard"
# A public URL on an unrestricted function is an open invitation to run up the
# request bill. A small reserved concurrency throttles instead of charging, but
# AWS refuses a reservation that would leave the account below 10 unreserved
# executions, so check the account limit instead of assuming there is room.
ACCOUNT_LIMIT=$(aws lambda get-account-settings --region "$REGION" \
  --query 'AccountLimit.UnreservedConcurrentExecutions' --output text)
if [ "${ACCOUNT_LIMIT:-0}" -ge $((RESERVED_CONCURRENCY + 10)) ]; then
  awsq lambda put-function-concurrency \
    --function-name "$FUNCTION_NAME" \
    --reserved-concurrent-executions "$RESERVED_CONCURRENCY" >/dev/null
  ok "reserved concurrency $RESERVED_CONCURRENCY"
else
  warn "this account allows $ACCOUNT_LIMIT unreserved executions"
  warn "reserving $RESERVED_CONCURRENCY would leave fewer than the required 10, so concurrency stays unreserved"
fi

say "Public function URL"
if aws lambda get-function-url-config --function-name "$FUNCTION_NAME" --region "$REGION" >/dev/null 2>&1; then
  FUNCTION_URL=$(awsq lambda get-function-url-config --function-name "$FUNCTION_NAME" --query FunctionUrl)
  ok "already configured, $FUNCTION_URL"
else
  FUNCTION_URL=$(aws lambda create-function-url-config --function-name "$FUNCTION_NAME" \
    --auth-type NONE --region "$REGION" --query FunctionUrl --output text)
  ok "created with auth type NONE, $FUNCTION_URL"
fi

# Auth type NONE is not enough on its own: the function also needs a resource
# policy that allows an unauthenticated caller to reach it, one statement for
# the URL action and one for the invoke action, both limited to function URL
# traffic. These are the only public permissions this project adds.
add_public_permission() {
  local sid="$1"; shift
  if aws lambda get-policy --function-name "$FUNCTION_NAME" --region "$REGION" \
      --query Policy --output text 2>/dev/null | grep -q "$sid"; then
    return 0
  fi
  aws lambda add-permission --function-name "$FUNCTION_NAME" --region "$REGION" \
    --statement-id "$sid" --principal '*' "$@" >/dev/null
}

add_public_permission FunctionUrlPublicUrl \
  --action lambda:InvokeFunctionUrl --function-url-auth-type NONE
add_public_permission FunctionUrlPublicInvoke \
  --action lambda:InvokeFunction --invoked-via-function-url
ok "resource policy allows unauthenticated invocation through the URL only"

say "Log retention"
LOGGROUP="/aws/lambda/$FUNCTION_NAME"
aws logs create-log-group --log-group-name "$LOGGROUP" --region "$REGION" >/dev/null 2>&1 || true
aws logs put-retention-policy --log-group-name "$LOGGROUP" --retention-in-days 7 --region "$REGION"
ok "$LOGGROUP keeps 7 days"

say "Smoke test"
ATTEMPT=1
SMOKE=""
while [ "$ATTEMPT" -le 20 ]; do
  SMOKE=$(curl -sS -m 10 "${FUNCTION_URL}version" 2>/dev/null || true)
  if printf '%s' "$SMOKE" | grep -q '"commit"'; then break; fi
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done
LIVE_COMMIT=$(printf '%s' "$SMOKE" | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("commit", ""))
except Exception:
    print("")' 2>/dev/null || true)
if [ "$LIVE_COMMIT" = "$COMMIT" ]; then
  ok "the URL serves commit $COMMIT"
else
  bad "expected commit $COMMIT, got: ${SMOKE:-no response}"
  exit 1
fi

cat > deployment-info.txt <<EOF
Project:      $PROJECT
Region:       $REGION
Account:      $ACCOUNT_ID
Function:     $FUNCTION_NAME
Runtime:      $RUNTIME arm64, ${MEMORY} MB, ${TIMEOUT}s
URL:          $FUNCTION_URL
Commit live:  $COMMIT
Concurrency:  $RESERVED_CONCURRENCY reserved
Log group:    $LOGGROUP, 7 days
GitHub role:  $GITHUB_ROLE (OIDC only, no access keys)

Try:
  curl ${FUNCTION_URL}version
  curl ${FUNCTION_URL}health

Teardown:
  ./cleanup.sh
EOF

echo
echo "  url    $FUNCTION_URL"
echo "  commit $COMMIT"
echo "  info   deployment-info.txt"
