#!/usr/bin/env bash
# Produces lambda.zip from the working tree. Every deployment artifact carries
# build-info.json so the running function can report the commit it came from.
set -euo pipefail

cd "$(dirname "$0")/.."

COMMIT="${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || echo dev)}"
REF="${GITHUB_REF_NAME:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo local)}"
RUN_ID="${GITHUB_RUN_ID:-local}"
BUILT_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

echo "==> Building lambda.zip"
echo "    commit $COMMIT on $REF, run $RUN_ID"

python3 - <<'PY'
import shutil
shutil.rmtree('dist', ignore_errors=True)
PY

mkdir -p dist
cp package.json package-lock.json dist/

# Production dependencies only. A test runner or a linter in the package is
# dead weight that slows every cold start.
( cd dist && npm ci --omit=dev --ignore-scripts --no-audit --no-fund >/dev/null )

cp -R src dist/src

# npm leaves empty scope directories behind when it omits dev dependencies.
python3 - <<'PY'
import os

for root, dirs, _files in os.walk('dist/node_modules', topdown=False):
    for name in dirs:
        path = os.path.join(root, name)
        if not os.listdir(path):
            os.rmdir(path)
PY

python3 - "$COMMIT" "$REF" "$RUN_ID" "$BUILT_AT" <<'PY'
import json
import sys

commit, ref, run_id, built_at = sys.argv[1:5]
with open('dist/build-info.json', 'w', encoding='utf-8') as handle:
    json.dump(
        {'commit': commit, 'ref': ref, 'runId': run_id, 'builtAt': built_at},
        handle,
        indent=2,
    )
    handle.write('\n')
PY

( cd dist && zip -qr ../lambda.zip . )

echo "==> lambda.zip $(du -h lambda.zip | cut -f1)"
unzip -p lambda.zip build-info.json
