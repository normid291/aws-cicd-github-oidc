#!/usr/bin/env bash
# Run this yourself. Creating IAM roles and OIDC providers is blocked for the
# agent, and it is the right kind of change for a human to make once.
#
# Creates:
#   - the GitHub OIDC provider for token.actions.githubusercontent.com
#   - GitHubActionsCicdRole, trusted only for pushes to main on this repo,
#     allowed to update exactly one Lambda function
#   - CicdLambdaExecutionRole, allowed only to write logs
#
# Safe to run more than once. It never grants account wide access.
set -euo pipefail

export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

REGION="${AWS_REGION:-eu-west-2}"
GITHUB_REPO="${GITHUB_REPO:-normid291/aws-cicd-github-oidc}"
ROLE_NAME="GitHubActionsCicdRole"
LAMBDA_ROLE_NAME="CicdLambdaExecutionRole"
FUNCTION_NAME="aws-cicd-github-oidc"
PROJECT="aws-cicd-github-oidc"
PROVIDER_URL="token.actions.githubusercontent.com"

GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "${BLUE}==> $*${NC}"; }
ok()  { echo -e "${GREEN}  ok    $*${NC}"; }
warn(){ echo -e "${YELLOW}  note  $*${NC}"; }
bad() { echo -e "${RED}  FAIL  $*${NC}"; }

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
FUNCTION_ARN="arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:${FUNCTION_NAME}"

TMPDIR_LOCAL=$(mktemp -d)
trap 'rm -rf "$TMPDIR_LOCAL"' EXIT

say "Account $ACCOUNT_ID, region $REGION, repository $GITHUB_REPO"

# ---------------------------------------------------------------------------
say "OIDC provider"
PROVIDERS=$(aws iam list-open-id-connect-providers --query 'OpenIDConnectProviderList[].Arn' --output text)
if printf '%s' "$PROVIDERS" | grep -q "$PROVIDER_URL"; then
  ok "provider already exists, leaving it alone"
else
  # Fetch the current thumbprint instead of copying one from a blog post. AWS
  # validates GitHub's certificate against its own trusted CA list, so this
  # value is mostly documentation, but a stale one is still a bad look.
  THUMBPRINT=$(openssl s_client -connect "${PROVIDER_URL}:443" -servername "$PROVIDER_URL" </dev/null 2>/dev/null \
    | openssl x509 -fingerprint -sha1 -noout 2>/dev/null \
    | sed 's/^.*=//; s/://g' || true)
  if [ -z "${THUMBPRINT:-}" ]; then
    THUMBPRINT="D367A47959A77B088BEC4FE3E7DD3EC9BA733AB5"
    warn "openssl could not read the certificate, using the value observed on 9 December 2026"
  fi
  aws iam create-open-id-connect-provider \
    --url "https://${PROVIDER_URL}" \
    --client-id-list sts.amazonaws.com \
    --thumbprint-list "$THUMBPRINT" >/dev/null
  ok "created, thumbprint ${THUMBPRINT:0:16}..."
fi

# ---------------------------------------------------------------------------
say "Lambda execution role"
if aws iam get-role --role-name "$LAMBDA_ROLE_NAME" >/dev/null 2>&1; then
  ok "$LAMBDA_ROLE_NAME already exists"
else
  cat > "$TMPDIR_LOCAL/lambda-trust.json" <<'JSON'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "lambda.amazonaws.com" },
    "Action": "sts:AssumeRole"
  }]
}
JSON
  aws iam create-role \
    --role-name "$LAMBDA_ROLE_NAME" \
    --assume-role-policy-document "file://$TMPDIR_LOCAL/lambda-trust.json" \
    --description "Execution role for the CI/CD demo function" \
    --tags Key=Project,Value="$PROJECT" Key=ManagedBy,Value=opencode Key=Environment,Value=demo >/dev/null
  ok "created $LAMBDA_ROLE_NAME"
fi

ATTACHED=$(aws iam list-attached-role-policies --role-name "$LAMBDA_ROLE_NAME" \
  --query "AttachedPolicies[?PolicyName=='AWSLambdaBasicExecutionRole'].PolicyName" --output text)
if [ -z "$ATTACHED" ]; then
  aws iam attach-role-policy --role-name "$LAMBDA_ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
  ok "attached AWSLambdaBasicExecutionRole"
else
  ok "AWSLambdaBasicExecutionRole already attached"
fi

# ---------------------------------------------------------------------------
say "GitHub Actions role"
# The subject is pinned to pushes to main on this repository. The original
# project used repo:owner/name:* which lets any branch, tag or fork pull
# request assume the role and write to the bucket.
#
# GitHub now embeds immutable numeric owner and repository IDs in the subject,
# so the value a tutorial shows (repo:owner/name:ref:refs/heads/main) never
# matches and the assume fails with a bare "not authorized". Both spellings are
# allowed, both exact, neither a wildcard.
SUBJECT_SHORT="repo:${GITHUB_REPO}:ref:refs/heads/main"
SUBJECT_IMMUTABLE="${OIDC_SUBJECT:-}"
if [ -n "$SUBJECT_IMMUTABLE" ]; then
  ok "using the subject passed in OIDC_SUBJECT"
elif command -v gh >/dev/null 2>&1; then
  OWNER_ID=$(gh api "repos/${GITHUB_REPO}" --jq '.owner.id' 2>/dev/null || true)
  REPO_ID=$(gh api "repos/${GITHUB_REPO}" --jq '.id' 2>/dev/null || true)
  if [ -n "${OWNER_ID:-}" ] && [ -n "${REPO_ID:-}" ]; then
    OWNER="${GITHUB_REPO%%/*}"
    NAME="${GITHUB_REPO##*/}"
    SUBJECT_IMMUTABLE="repo:${OWNER}@${OWNER_ID}/${NAME}@${REPO_ID}:ref:refs/heads/main"
  fi
fi
if [ -z "$SUBJECT_IMMUTABLE" ]; then
  warn "gh is unavailable, so only the short subject is allowed"
  SUBJECTS="\"${SUBJECT_SHORT}\""
else
  ok "subject ${SUBJECT_IMMUTABLE}"
  SUBJECTS="\"${SUBJECT_SHORT}\", \"${SUBJECT_IMMUTABLE}\""
fi

cat > "$TMPDIR_LOCAL/github-trust.json" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {
      "Federated": "arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${PROVIDER_URL}"
    },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": [${SUBJECTS}]
      }
    }
  }]
}
JSON

if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROLE_NAME" \
    --policy-document "file://$TMPDIR_LOCAL/github-trust.json"
  ok "$ROLE_NAME exists, trust policy rewritten"
else
  aws iam create-role \
    --role-name "$ROLE_NAME" \
    --assume-role-policy-document "file://$TMPDIR_LOCAL/github-trust.json" \
    --description "GitHub Actions deployment role for ${GITHUB_REPO}" \
    --tags Key=Project,Value="$PROJECT" Key=ManagedBy,Value=opencode Key=Environment,Value=demo >/dev/null
  ok "created $ROLE_NAME"
fi

# Read the function, replace its code, read its URL. Nothing else.
cat > "$TMPDIR_LOCAL/github-policy.json" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ReadFunction",
      "Effect": "Allow",
      "Action": [
        "lambda:GetFunction",
        "lambda:GetFunctionConfiguration",
        "lambda:GetFunctionUrlConfig"
      ],
      "Resource": "${FUNCTION_ARN}"
    },
    {
      "Sid": "DeployFunctionCode",
      "Effect": "Allow",
      "Action": "lambda:UpdateFunctionCode",
      "Resource": "${FUNCTION_ARN}"
    }
  ]
}
JSON

aws iam put-role-policy --role-name "$ROLE_NAME" \
  --policy-name GitHubActionsDeploy --policy-document "file://$TMPDIR_LOCAL/github-policy.json"
ok "inline policy GitHubActionsDeploy written"

# ---------------------------------------------------------------------------
echo
echo "Account:   $ACCOUNT_ID"
echo "Region:    $REGION"
echo "Function:  $FUNCTION_NAME"
echo "Roles:     $ROLE_NAME, $LAMBDA_ROLE_NAME"
echo
echo "Next: run ./deploy.sh, then set the repository variables with"
echo "  gh variable set AWS_ACCOUNT_ID --body $ACCOUNT_ID"
echo "  gh variable set AWS_REGION --body $REGION"
echo "  gh variable set DEPLOY_ENABLED --body true"
echo
echo "To remove the IAM pieces later (the cleanup script leaves them alone):"
echo "  aws iam delete-role-policy --role-name $ROLE_NAME --policy-name GitHubActionsDeploy"
echo "  aws iam delete-role --role-name $ROLE_NAME"
echo "  aws iam detach-role-policy --role-name $LAMBDA_ROLE_NAME --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
echo "  aws iam delete-role --role-name $LAMBDA_ROLE_NAME"
echo "  aws iam delete-open-id-connect-provider --open-id-connect-provider-arn arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${PROVIDER_URL}"
