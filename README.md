# tglab-hola

Small FastAPI service. `GET /` returns a greeting with the market, whether tipping applies,
the AWS region, the environment and the build version. `GET /health` returns `ok` as plain text.

## Configuration

Everything is read from environment variables in `app/config.py`:

| Variable | Default | Notes |
|---|---|---|
| `APP_MARKET` | `MX` | `MX` or `ES`, case-insensitive. Anything else falls back to `MX` with a warning. |
| `APP_MARKET_LABEL` | `México` / `España` | Name used in the greeting; the default follows the market. |
| `TIP_ENABLED` | `true` for MX, `false` for ES | Only `true`/`false` (any case); other values use the market default. |
| `APP_VERSION` | `dev` | Short commit SHA, set at build time by `scripts/publish.sh`. |
| `AWS_REGION` | `local` | |
| `APP_ENV` | `local` | |
| `PORT` | `8080` | Non-numeric or out-of-range values fall back to 8080. |

## Running locally

Tests run in the `test` stage of the Dockerfile, so Docker is all you need:

    docker build --platform linux/amd64 --target test .
    docker build --platform linux/amd64 --build-arg APP_VERSION=$(git rev-parse --short=7 HEAD) -t tglab-hola .
    docker run --rm --platform linux/amd64 --read-only -p 8080:8080 -e APP_MARKET=ES tglab-hola
    curl localhost:8080/health
    curl localhost:8080/

The image runs as UID 10001, writes nothing to disk, logs to stdout and exits cleanly on SIGTERM.

## Deployment

Which commit runs in each region is set in `deploy/targets.json`, one full commit SHA per
region in `DEPLOY_REGIONS`:

    {"us-east-1": "<40-char SHA>", "us-west-2": "<40-char SHA>"}

A push to `main` triggers the CodeBuild project, which runs `buildspec.yml`.
`scripts/preflight.sh` checks the required variables and the credentials, and
`scripts/changes.sh` compares the push with the previous `main` commit
(`CODEBUILD_WEBHOOK_PREV_COMMIT`) to pick the mode:

- `build`: the manifest did not change. Run the tests, then `scripts/publish.sh` builds the
  image and pushes it to ECR in `ECR_PRIMARY_REGION`, tagged with the full commit SHA. Nothing
  is deployed. Tags are immutable; if the tag already exists, as in a retried build, build and
  push are skipped.
- `deploy`: only the manifest changed. No image is built.
- `build deploy`: the manifest and other files changed, or the previous commit cannot be
  determined. Publish first, then deploy. A commit cannot deploy its own image: the manifest
  can only point to SHAs that are already in ECR.

`scripts/deploy.sh` first validates the manifest (exactly the regions in `DEPLOY_REGIONS`, full
SHAs only), then goes through the regions in order. For each one it waits for that region's
SHA in ECR, checks that the digest matches the primary region's, and leaves the region alone
if its service already runs that digest. Otherwise it
registers a new revision of the service's current task definition with only the container
image changed, updates the service, and waits until the rollout is `COMPLETED`. The first
region that fails stops the deploy; the remaining regions are left untouched and listed in the
summary. A region whose cluster or service does not exist yet is skipped with a warning.

Waits can be tuned with `REPLICA_TIMEOUT` (900 s), `REPLICA_POLL_INTERVAL` (10 s),
`ROLLOUT_TIMEOUT` (300 s) and `ROLLOUT_POLL_INTERVAL` (10 s).

## Contract with the infrastructure

This app decides which image runs; the infrastructure decides how it runs.
The image each region runs is pinned in `deploy/targets.json`; to change it, merge a change to that file.

The CI project must inject these variables (`REQUIRED_VARS` in `scripts/lib.sh`); if any is
missing, the build fails before calling AWS:

- `AWS_ACCOUNT_ID`, `ECR_REPOSITORY`, `ECR_PRIMARY_REGION`, `DEPLOY_ENV`, `CONTAINER_NAME`
- `DEPLOY_REGIONS`: space-separated `region:short` pairs, e.g. `us-east-1:use1 us-west-2:usw2`

For each `region:short` pair, the deploy expects cluster `tglab-${DEPLOY_ENV}-<short>-ecs`,
service `tglab-${DEPLOY_ENV}-<short>-hola`, a single container named `CONTAINER_NAME` in the
service's task definition, and an ECR repository in that region fed by replication.

Task definitions always reference the image by digest from the region's own repository:
`<account-id>.dkr.ecr.<region>.amazonaws.com/tglab-hola@sha256:<digest>`. Everything else in
the task definition (environment, roles, logging, CPU and memory, tags) is kept as the
infrastructure defined it. The container listens on `0.0.0.0:8080`, `GET /health` is the
health check endpoint, and the image works with a read-only root filesystem.
