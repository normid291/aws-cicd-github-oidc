#!/usr/bin/env bash
# Reads everything back from the account and calls the live URL. Nothing here
# trusts the deploy script's word for what happened.
set -uo pipefail

export AWS_RETRY_MODE=adaptive
export AWS_MAX_ATTEMPTS=10

cd "$(dirname "$0")"

REGION="${AWS_REGION:-eu-west-2}"
FUNCTION_NAME="aws-cicd-github-oidc"
GITHUB_ROLE="GitHubActionsCicdRole"
GITHUB_REPO="normid291/aws-cicd-github-oidc"
EXPECTED_CONCURRENCY=5

GREEN='\033[0;32m'; BLUE='\033[0;34m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "\n${BLUE}==> $*${NC}"; }
ok()  { echo -e "${GREEN}  ok    $*${NC}"; }
bad() { echo -e "${RED}  FAIL  $*${NC}"; FAILED=1; }

FAILED=0
awsq() { aws "$@" --region "$REGION" --output text; }

say "Function"
CONFIG=$(aws lambda get-function-configuration --function-name "$FUNCTION_NAME" --region "$REGION" --output json 2>/dev/null)
if [ -z "$CONFIG" ]; then
  bad "function $FUNCTION_NAME does not exist"
  exit 1
fi

field() { printf '%s' "$CONFIG" | python3 -c "import json,sys; v=json.load(sys.stdin).get('$1'); print(v)"; }

check() { # label, actual, expected
  if [ "$2" = "$3" ]; then ok "$1 is $2"; else bad "$1 is $2, expected $3"; fi
}

check "runtime"        "$(field Runtime)"        "nodejs22.x"
check "architecture"   "$(field Architectures | tr -d "[]' ")" "arm64"
check "handler"        "$(field Handler)"        "src/lambda.handler"
check "memory"         "$(field MemorySize)"     "512"
check "timeout"        "$(field Timeout)"        "10"
check "state"          "$(field State)"          "Active"
check "last update"    "$(field LastUpdateStatus)" "Successful"

ENVKEYS=$(printf '%s' "$CONFIG" | python3 -c '
import json,sys
env = json.load(sys.stdin).get("Environment") or {}
print(" ".join(sorted((env.get("Variables") or {}).keys())))
')
if printf '%s' "$ENVKEYS" | grep -Eiq 'secret|token|password|key'; then
  bad "environment looks like it holds a credential: $ENVKEYS"
else
  ok "environment variables: ${ENVKEYS:-none}, no credentials"
fi

say "Cost guard"
ACCOUNT_LIMIT=$(aws lambda get-account-settings --region "$REGION" \
  --query 'AccountLimit.UnreservedConcurrentExecutions' --output text 2>/dev/null)
CONCURRENCY=$(awsq lambda get-function-concurrency --function-name "$FUNCTION_NAME" \
  --query ReservedConcurrentExecutions 2>/dev/null | awk '{print $1}')
if [ -n "${CONCURRENCY:-}" ] && [ "${CONCURRENCY}" != "None" ]; then
  check "reserved concurrency" "$CONCURRENCY" "$EXPECTED_CONCURRENCY"
elif [ "${ACCOUNT_LIMIT:-0}" -lt $((EXPECTED_CONCURRENCY + 10)) ]; then
  ok "concurrency unreserved: the account allows only $ACCOUNT_LIMIT so a reservation is refused"
else
  bad "concurrency is unreserved although the account allows $ACCOUNT_LIMIT"
fi

say "Public surface"
URL_JSON=$(aws lambda get-function-url-config --function-name "$FUNCTION_NAME" --region "$REGION" --output json 2>/dev/null)
if [ -z "$URL_JSON" ]; then
  bad "no function URL configured"
  FUNCTION_URL=""
else
  FUNCTION_URL=$(printf '%s' "$URL_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["FunctionUrl"])')
  AUTH=$(printf '%s' "$URL_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["AuthType"])')
  ok "$FUNCTION_NAME URL is $FUNCTION_URL"
  if [ "$AUTH" = "NONE" ]; then
    ok "auth type NONE, anyone with the URL can call it (intended, see README)"
  else
    bad "auth type is $AUTH"
  fi
fi

say "Logs"
RETENTION=$(aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "/aws/lambda/$FUNCTION_NAME" \
  --query 'logGroups[0].retentionInDays' 2>/dev/null | tr -d '"')
check "log retention days" "${RETENTION:-none}" "7"

say "GitHub role trust policy"
TRUST=$(aws iam get-role --role-name "$GITHUB_ROLE" \
  --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null)
if [ -z "$TRUST" ]; then
  bad "role $GITHUB_ROLE does not exist"
else
  AUD=$(printf '%s' "$TRUST" | python3 -c '
import json,sys
doc = json.load(sys.stdin)
print(doc["Statement"][0]["Condition"]["StringEquals"].get("token.actions.githubusercontent.com:aud", ""))
')
  SUBS=$(printf '%s' "$TRUST" | python3 -c '
import json,sys
doc = json.load(sys.stdin)
raw = doc["Statement"][0]["Condition"]["StringEquals"].get("token.actions.githubusercontent.com:sub", "")
values = raw if isinstance(raw, list) else [raw]
for value in values:
    print(value)
')
  check "audience" "$AUD" "sts.amazonaws.com"

  # GitHub now puts immutable numeric IDs in the subject, so both of these are
  # legitimate and nothing else is.
  ALLOWED='^repo:normid291(@[0-9]+)?/aws-cicd-github-oidc(@[0-9]+)?:ref:refs/heads/main$'
  UNEXPECTED=0
  COUNT=0
  while IFS= read -r SUB; do
    [ -z "$SUB" ] && continue
    COUNT=$((COUNT + 1))
    if printf '%s' "$SUB" | grep -qE "$ALLOWED"; then
      ok "subject $SUB"
    else
      bad "subject ${SUB} is not main on this repository"
      UNEXPECTED=1
    fi
  done <<< "$SUBS"

  [ "$COUNT" -gt 0 ] || bad "no subject condition at all"
  if printf '%s' "$SUBS" | grep -qE ':\*|\?|\*'; then
    bad "a subject contains a wildcard, any branch or fork could assume the role"
  else
    ok "no wildcard in any subject"
  fi
fi

say "GitHub role permissions"
POLICY=$(aws iam get-role-policy --role-name "$GITHUB_ROLE" --policy-name GitHubActionsDeploy \
  --query 'PolicyDocument' --output json 2>/dev/null)
if [ -z "$POLICY" ]; then
  bad "inline policy GitHubActionsDeploy is missing"
else
  printf '%s' "$POLICY" | python3 -c '
import json,sys
doc = json.load(sys.stdin)
actions = sorted({a for s in doc["Statement"] for a in ([s["Action"]] if isinstance(s["Action"], str) else s["Action"])})
resources = {s["Resource"] for s in doc["Statement"]}
print("  actions:", ", ".join(actions))
bad = [a for a in actions if a.endswith(":*") or a == "*"]
print("  FAIL  wildcard action:", bad) if bad else print("  ok    every action is specific")
print("  FAIL  wildcard resource") if "*" in resources else print("  ok    every resource is a specific ARN")
' | tee /tmp/opencode/p5-role-policy.txt
  grep -q "FAIL" /tmp/opencode/p5-role-policy.txt && FAILED=1
fi

say "Repository never stores AWS credentials"
# A mention of the variable inside a guard is fine. What must not exist is an
# assignment, an action input, or a secret reference that hands one to a job.
if grep -rqE '^[[:space:]]*AWS_(SECRET_)?ACCESS_KEY[[:space:]]*:|aws-access-key-id[[:space:]]*:|secrets\.AWS_(SECRET_)?ACCESS_KEY' .github/ 2>/dev/null; then
  bad "a workflow configures or consumes a static AWS credential"
else
  ok "no static credential configured in .github/"
fi
if grep -q 'id-token: write' .github/workflows/ci-cd.yml 2>/dev/null; then
  ok "workflow requests an OIDC token"
else
  bad "workflow does not request id-token: write"
fi

say "Live URL"
if [ -z "$FUNCTION_URL" ]; then
  bad "no URL to call"
else
  CODE=$(curl -sS -m 15 -o /tmp/opencode/p5-home.json -w '%{http_code}' "${FUNCTION_URL}" 2>/dev/null || echo 000)
  [ "$CODE" = "200" ] && ok "GET / returned 200" || bad "GET / returned $CODE"

  CODE=$(curl -sS -m 15 -o /tmp/opencode/p5-health.json -w '%{http_code}' "${FUNCTION_URL}health" 2>/dev/null || echo 000)
  if [ "$CODE" = "200" ] && grep -q '"healthy"' /tmp/opencode/p5-health.json; then
    ok "GET /health returned 200 and healthy"
  else
    bad "GET /health returned $CODE"
  fi

  CODE=$(curl -sS -m 15 -o /tmp/opencode/p5-missing.json -w '%{http_code}' "${FUNCTION_URL}nope" 2>/dev/null || echo 000)
  [ "$CODE" = "404" ] && ok "GET /nope returned 404" || bad "GET /nope returned $CODE"

  CODE=$(curl -sS -m 15 -D /tmp/opencode/p5-version.headers -o /tmp/opencode/p5-version.json -w '%{http_code}' "${FUNCTION_URL}version" 2>/dev/null || echo 000)
  if [ "$CODE" = "200" ]; then
    LIVE_COMMIT=$(python3 -c 'import json;print(json.load(open("/tmp/opencode/p5-version.json"))["commit"])')
    ok "GET /version returned 200, commit $LIVE_COMMIT"
    if printf '%s' "$LIVE_COMMIT" | grep -qE '^[0-9a-f]{40}$'; then
      ok "commit is a real 40 character sha, not a placeholder"
    else
      bad "commit $LIVE_COMMIT is not a git sha"
    fi
    if grep -qi '^x-powered-by' /tmp/opencode/p5-version.headers; then
      bad "response advertises x-powered-by"
    else
      ok "response does not advertise the framework"
    fi
  else
    bad "GET /version returned $CODE"
  fi

  HEAD_SHA=$(git rev-parse HEAD 2>/dev/null || true)
  if [ -n "$HEAD_SHA" ] && [ "${LIVE_COMMIT:-}" = "$HEAD_SHA" ]; then
    ok "live commit matches HEAD ($HEAD_SHA)"
  else
    echo "  note  local HEAD ${HEAD_SHA:0:12} differs from live ${LIVE_COMMIT:0:12} (a commit is ahead of the deployment)"
  fi
fi

echo
if [ "$FAILED" = "0" ]; then
  echo -e "${GREEN}All checks passed${NC}"
else
  echo -e "${RED}Some checks failed${NC}"
fi
exit "$FAILED"
