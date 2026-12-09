#!/usr/bin/env bash
# Removes the function, its URL and its logs, then checks that they are gone.
# The IAM roles are left in place on purpose, because they are reusable and
# deleting them is an account level change. The exact commands are printed.
set -uo pipefail

export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

cd "$(dirname "$0")"

REGION="${AWS_REGION:-eu-west-2}"
FUNCTION_NAME="aws-cicd-github-oidc"
LOGGROUP="/aws/lambda/$FUNCTION_NAME"
GITHUB_ROLE="GitHubActionsCicdRole"
LAMBDA_ROLE="CicdLambdaExecutionRole"

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "\n${BLUE}==> $*${NC}"; }
ok()  { echo -e "${GREEN}  ok    $*${NC}"; }
warn(){ echo -e "${YELLOW}  note  $*${NC}"; }
bad() { echo -e "${RED}  FAIL  $*${NC}"; FAILED=1; }

FAILED=0
awsq() { aws "$@" --region "$REGION" --output text; }

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo '<your-account-id>')

YES=0
for arg in "$@"; do
  case "$arg" in
    --yes|-y) YES=1 ;;
    *) echo "unknown option: $arg"; exit 2 ;;
  esac
done

if [ "$YES" != "1" ]; then
  echo "This deletes the Lambda function $FUNCTION_NAME, its public URL and its logs."
  printf "Type %s to continue: " "$FUNCTION_NAME"
  read -r ANSWER
  if [ "$ANSWER" != "$FUNCTION_NAME" ]; then
    echo "cancelled"
    exit 1
  fi
fi

say "Function URL"
if aws lambda get-function-url-config --function-name "$FUNCTION_NAME" --region "$REGION" >/dev/null 2>&1; then
  awsq lambda delete-function-url-config --function-name "$FUNCTION_NAME" >/dev/null 2>&1 || true
  if aws lambda get-function-url-config --function-name "$FUNCTION_NAME" --region "$REGION" >/dev/null 2>&1; then
    bad "function URL config still exists"
  else
    ok "function URL removed"
  fi
else
  ok "no function URL to remove"
fi

say "Function"
if aws lambda get-function --function-name "$FUNCTION_NAME" --region "$REGION" >/dev/null 2>&1; then
  awsq lambda delete-function --function-name "$FUNCTION_NAME" >/dev/null 2>&1 || true
  for attempt in $(seq 1 20); do
    if ! aws lambda get-function --function-name "$FUNCTION_NAME" --region "$REGION" >/dev/null 2>&1; then
      break
    fi
    sleep 3
  done
fi
if aws lambda get-function --function-name "$FUNCTION_NAME" --region "$REGION" >/dev/null 2>&1; then
  bad "function still exists"
else
  ok "function gone"
fi

say "Log group"
aws logs delete-log-group --log-group-name "$LOGGROUP" --region "$REGION" >/dev/null 2>&1 || true
LEFT=$(aws logs describe-log-groups --log-group-name-prefix "$LOGGROUP" --region "$REGION" \
  --query 'length(logGroups)' --output text 2>/dev/null)
if [ "${LEFT:-0}" = "0" ]; then
  ok "logs gone"
else
  bad "log group still exists"
fi

say "Local files"
python3 - <<'PY'
import os
for name in ('deployment-info.txt', 'lambda.zip'):
    if os.path.exists(name):
        os.remove(name)
        print(f'  removed {name}')
PY
python3 - <<'PY'
import shutil
shutil.rmtree('dist', ignore_errors=True)
PY

say "Result"
if [ "$FAILED" = "0" ]; then
  echo -e "${GREEN}  everything this script owns is gone${NC}"
else
  echo -e "${RED}  something survived, see above${NC}"
fi

cat <<EOF

Left in place on purpose, all free:
  role $GITHUB_ROLE with inline policy GitHubActionsDeploy
  role $LAMBDA_ROLE with AWSLambdaBasicExecutionRole
  the GitHub OIDC provider for token.actions.githubusercontent.com

To remove them as well:
  aws iam delete-role-policy --role-name $GITHUB_ROLE --policy-name GitHubActionsDeploy
  aws iam delete-role --role-name $GITHUB_ROLE
  aws iam detach-role-policy --role-name $LAMBDA_ROLE --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
  aws iam delete-role --role-name $LAMBDA_ROLE
  aws iam delete-open-id-connect-provider --open-id-connect-provider-arn arn:aws:iam::$ACCOUNT_ID:oidc-provider/token.actions.githubusercontent.com
EOF

exit "$FAILED"
