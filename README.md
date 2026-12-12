# aws-cicd-github-oidc

A CI/CD pipeline that lints, tests, scans for secrets and builds on every push,
then deploys to AWS only when all of that passes and only from `main`. There is
no AWS access key anywhere in the repository, in GitHub, or on a runner. The
credentials are a token GitHub mints for one job, exchanged through OpenID
Connect for a role that can update exactly one function.

Built as Project 5 of an AWS engineering series, where the brief was a pipeline
that tests every commit and deploys successful builds to production with no
manual step.

**Status:** the deployment was verified end to end on 9 December 2026 and torn
down on 12 December 2026, so the URL below no longer answers. Everything in this
README was read back from the live account at the time; the pipeline, the roles
and the OIDC provider are still in place and `./deploy.sh` plus
`./iam/create-roles.sh` rebuild it from scratch.

## What it deploys

```
  push to main
       |
       v
  GitHub Actions
  lint -> test -> build -> secret scan
       |                      all must pass
       v
  OIDC token (id-token: write)
       |
       v
  sts:AssumeRoleWithWebIdentity
       |
       v
  GitHubActionsCicdRole
  lambda:UpdateFunctionCode on one ARN
       |
       v
  aws lambda update-function-code
       |
       v
  https://....lambda-url.eu-west-2.on.aws/version
  {"commit":"195e958...","runId":"48315860970"}
```

The last line is the point. Every package carries `build-info.json`, written by
`scripts/build.sh` from `$GITHUB_SHA`, so the live endpoint reports the commit
that built it and the pipeline fails if the two disagree.

## Why Lambda and a function URL

The original project deploys to an S3 bucket behind CloudFront. CloudFront is
blocked on this account, so that path is not available here, and the original
`configure-aws.sh` would have died at step 4 after already creating the OIDC
provider, the role and the bucket.

A Lambda function with a function URL gives the same things without the extra
moving parts: HTTPS on a stable hostname, no bucket, no distribution, no
invalidation, and nothing to keep in sync. More importantly it actually runs
the application. The original deployed by copying Express source into a bucket,
where nothing ever executed it.

## Zero stored credentials

| Thing | Value |
|---|---|
| AWS access keys in the repository | none |
| AWS secrets in GitHub | none |
| GitHub secrets at all | none |
| Repository variables | `AWS_ACCOUNT_ID`, `AWS_REGION`, `DEPLOY_ENABLED` |
| Permission requested by the job | `id-token: write` |
| Credential lifetime | one job, temporary session |

The three variables are not secrets. An account ID and a region are not
sensitive, and `DEPLOY_ENABLED` is a switch so the deploy job does nothing
until the function exists.

`verify.sh` greps the workflows for a credential assignment, an
`aws-access-key-id` input or a `secrets.AWS_*` reference and fails if it finds
one. The deploy job also asserts that it is holding a session token and that
the caller is `assumed-role/GitHubActionsCicdRole/*`, which is a temporary
identity rather than a key.

## Pipeline

| Stage | What it does | Fails the run |
|---|---|---|
| Lint | `eslint .` with flat config | yes |
| Test | `jest --coverage`, including the real Lambda handler driven by a payload format 2.0 event | yes |
| Build | `scripts/build.sh`, production dependencies only, `build-info.json` stamped from `$GITHUB_SHA` | yes |
| Build check | asserts the stamp equals `$GITHUB_SHA` | yes |
| Secret scan | `gitleaks detect` over the history | yes |
| Deploy | assumes the role, updates the function, waits, then reads `/version` and requires the commit to match | yes |

Deploy runs only when `github.event_name != 'pull_request'`, so a fork cannot
reach it, and only when `vars.DEPLOY_ENABLED == 'true'`.

## Proof, from the account and the runs

| Check | Result |
|---|---|
| Deploy run | `48315860970`, commit `195e958`, all five jobs success |
| Live `/version` | `{"commit":"195e9587e84b05b26ffa6cad093b50da4782e664","ref":"main","runId":"48315860970"}` |
| Which run built it | `runId` is the GitHub Actions run ID, not a local build |
| Documentation commits deploy too | run `48316537152`, commit `22c9018`, five jobs success, live commit moved to `22c9018` |
| Red CI with deploy enabled | PR #2, `Test` failed, `Deploy` skipped, live commit unchanged |
| Red CI before setup | PR #1, `Test` failed, `Deploy` skipped |
| First green run | `48284273146`, four CI jobs green, deploy skipped because `DEPLOY_ENABLED` was unset |
| Function | `nodejs22.x`, arm64, 512 MB, 10 s, `Active`, `LastUpdateStatus Successful` |
| Function URL | auth type `NONE`, reachable, `GET /`, `/health`, `/api/info`, `/version` all 200, unknown path 404 |
| OIDC provider | `token.actions.githubusercontent.com`, audience `sts.amazonaws.com` |
| Trust policy | two exact subjects, both pinned to `ref:refs/heads/main`, no wildcard |
| Inline policy | four specific Lambda actions on one ARN, no `*` action, no `*` resource |
| Log retention | 7 days |
| Stored credentials | none |

## What the original project got wrong

| Problem | Effect |
|---|---|
| `ci-cd.yml` runs `npm run build`, and the generated `package.json` has no `build` script | The deploy job dies at the build step, before it ever reaches AWS |
| Three different secret names across the README, `aws-config.txt` and the workflow (`S3_BUCKET_NAME` vs `S3_BUCKET`, `CLOUDFRONT_DISTRIBUTION_ID` vs `CF_DISTRIBUTION_ID`) | Following the documentation sets secrets the workflow never reads, so the deploy syncs to an empty bucket name |
| `if: ${{ secrets.CLOUDFRONT_DISTRIBUTION_ID != '' }}` | The `secrets` context is not available in `if`, so the condition cannot do what it claims |
| `upload-artifact@v3`, `setup-node@v3`, `checkout@v3` | Retired. The runner refuses them now |
| Deploy syncs Express source to S3 | Nothing executes. The "deployment" is a copy of files in a bucket |
| `--thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1` | Stale. The certificate in front of `token.actions.githubusercontent.com` presents `D367A47959A77B088BEC4FE3E7DD3EC9BA733AB5` today, and the script now reads it live |
| Trust policy `repo:owner/repo:*` | Any branch, any tag, and a pull request from any fork can assume the role that writes to the bucket |
| Console steps attach `AmazonS3FullAccess` and `CloudFrontFullAccess` | Contradicts the least-privilege inline policy two steps earlier, and grants account wide access |
| `configure-aws.sh` swallows role creation errors with `|| echo "already exists"` | A genuinely broken trust policy is reported as success, then the script fails later at `put-role-policy` |
| `cleanup-aws.sh` never deletes the inline policy | `delete-role` fails with `DeleteConflict`, the error is discarded, and the script still prints a green tick |
| `cleanup-aws.sh` deletes `aws-config.txt` regardless | A failed teardown loses the identifiers needed to retry it |
| `setup-project.sh` overwrites `package.json` after installing dependencies | The lockfile no longer matches, and `npm ci` fails |

## What only a live run could teach

Four things the local tests could not see, all fixed:

1. `aws lambda get-function` without `--region` looks in the CLI default,
   `us-east-1`, so a rerun tried to create a function that already existed.
2. `update-function-configuration` rejects `--architectures`. Architecture is
   fixed at creation, so it is set once there and only asserted afterwards.
3. Auth type `NONE` on a function URL still returns `Forbidden` until the
   function has a resource policy allowing unauthenticated invocation.
4. Reserved concurrency was refused: this account allows 10 unreserved
   executions and a reservation may not take it below 10. The script now reads
   the account limit first and reports why it is skipping.

There was also the assume failure. The token GitHub issued said:

```
sub: repo:normid291@137697359/aws-cicd-github-oidc@1489749921:ref:refs/heads/main
```

GitHub now embeds immutable numeric owner and repository IDs in the subject, so
the `repo:owner/name:ref:refs/heads/main` that every tutorial uses can never
match. STS answers with a bare `not authorized to perform
sts:AssumeRoleWithWebIdentity`, with no mention of the condition. The workflow
has a step that prints `sub`, `aud`, `ref` and `event_name`, and the trust policy
now allows both spellings, each exact.

## Layout

```
.github/workflows/ci-cd.yml   lint, test, build, scan, deploy
src/app.js                    Express routes, shared by Lambda and local runs
src/lambda.js                 handler, one adapter instance reused across calls
src/build-info.js             reads the stamped commit, falls back to dev
scripts/build.sh              dist/, production deps, build-info.json, lambda.zip
iam/create-roles.sh           run once by you, IAM writes are blocked for the agent
deploy.sh                     function, URL, permissions, logs, smoke test
verify.sh                     reads the account back and calls the live URL
cleanup.sh                    verified teardown of what this project owns
tests/app.test.js             six route tests
tests/lambda.test.js          four tests through the real Lambda adapter
```

## Setup

1. Create the IAM pieces, once. This script exists because creating IAM roles
   and OIDC providers is blocked for the agent, and it is the right kind of
   change for a human to make.

   ```bash
   ./iam/create-roles.sh
   ```

   It creates the OIDC provider, `GitHubActionsCicdRole` and
   `CicdLambdaExecutionRole`, and it is safe to run twice. It reads the
   immutable owner and repository IDs from the GitHub API so the subject
   matches what GitHub actually issues.

2. Deploy the function so there is something to update.

   ```bash
   ./deploy.sh
   ```

3. Point the pipeline at it.

   ```bash
   gh variable set AWS_ACCOUNT_ID --body <account-id>
   gh variable set AWS_REGION --body eu-west-2
   gh variable set DEPLOY_ENABLED --body true
   ```

4. Push to `main`. The deploy job updates the function and then requires the
   live commit to match.

## Verify

```bash
./verify.sh
```

Everything it prints is read back from the account or fetched from the URL.
Nothing is taken from `deployment-info.txt` or from what `deploy.sh` said it
did. It exits nonzero on the first disagreement.

## Cost

Effectively zero, and nothing bills while idle.

| Piece | Free tier | This project |
|---|---|---|
| Lambda requests | 1M per month | a handful |
| Lambda compute | 400,000 GB-seconds per month at 512 MB | a fraction of a second per call |
| Function URL | no charge | no charge |
| CloudWatch Logs | 5 GB ingest per month | kilobytes, kept 7 days |
| IAM, OIDC provider | no charge | no charge |
| Actions minutes | free on a public repository | free |

Worst case, a million requests would cost about 20 cents in requests plus a few
seconds of compute. The endpoint serves static JSON from no data store and has
no write path.

The reserved concurrency guard was attempted and is impossible on this account:
see the live-run notes above. That is the one cost control this deployment does
not have, so the URL is a public unauthenticated endpoint by design and should
be deleted rather than left running.

## Limitations

- The function URL is public. `NONE` means no key, no signature, no IAM. It
  serves read only JSON, and every response is static apart from uptime.
- No reserved concurrency, because the account limit is 10 unreserved
  executions. A flood is not throttled by configuration.
- No custom domain, no WAF, no CloudFront. All three were out of scope here.
- No versions or aliases, so there is no atomic rollback. Rolling back means
  reverting the commit and letting the pipeline deploy again.
- Express 4 rather than 5, because the adapter used here targets the 4 line.
- The handler prints the OIDC claims on every deploy. That is deliberate: it is
  the cheapest way to debug an assume failure, and the values are not secret.

## Teardown

```bash
./cleanup.sh          # asks you to type aws-cicd-github-oidc first
./cleanup.sh --yes    # no prompt
```

It removes the function URL, the resource policy with it, the function and the
log group, then reads each one back and exits nonzero naming anything that
survived. Tested against a stub in three states: present, already absent, and a
delete that does not take effect.

This was run on 12 December 2026. The function, its URL, the resource policy and
the log group are gone, and the URL now answers `403`. The account was read back
afterwards: no functions, no log groups, no buckets, no instances, no database,
no security groups beyond `default`.

The IAM roles and the OIDC provider are deliberately left alone, because they
are reusable and deleting them is an account level change. The script prints
the five commands that remove them. After the teardown `DEPLOY_ENABLED` was set
to `false` in the repository, so a later push runs the four CI jobs and skips the
deploy instead of failing against a function that no longer exists.

## Deployment record

Read back from the account and the live URL on 9 December 2026. The live rows
describe the deployment as it stood on that date; the teardown row records what
replaced it on 12 December.

| Item | Value |
|---|---|
| Region | `eu-west-2` |
| Account | `390866253808` |
| Function | `aws-cicd-github-oidc`, `nodejs22.x`, arm64, 512 MB, 10 s |
| URL | `https://3nu4vrvnrisxpogp5oujkwjemm0zrbax.lambda-url.eu-west-2.on.aws/` |
| Deployed by | GitHub Actions run `48315860970`, commit `195e958`, the last change to application code |
| Deploy job duration | 22 seconds |
| Live commit | `195e9587e84b05b26ffa6cad093b50da4782e664` in that run. Every push is deployed, documentation included, so the live commit always tracks the tip of `main` |
| Function URL auth | `NONE`, two statements, `lambda:InvokeFunctionUrl` and `lambda:InvokeFunction` limited to function URL traffic |
| OIDC provider | `arn:aws:iam::390866253808:oidc-provider/token.actions.githubusercontent.com` |
| Deployment role | `GitHubActionsCicdRole`, four Lambda actions on one ARN |
| Execution role | `CicdLambdaExecutionRole`, `AWSLambdaBasicExecutionRole` only |
| Log group | `/aws/lambda/aws-cicd-github-oidc`, retention 7 days |
| Reserved concurrency | none, account limit is 10 unreserved |
| Stored credentials | none |
| Teardown | Run on 12 December 2026, function, URL, resource policy and log group deleted and the account read back clean |
