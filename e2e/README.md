# hello-aws e2e tests

Self-contained **browser + API** end-to-end tests for a Unique deployment on
AWS. No dependency on any private repo or package — **fork this repo, point it
at your own tenant, and run.**

## What's covered

| Surface | Tier | Flows |
| --- | --- | --- |
| Browser (Chromium) | `@watchdog` | OIDC login → simple chat → file upload/ingestion → create Space V2 |
| Browser (Chromium) | `@smoke` | broader per-area UI checks (KB, spaces, chat variants) |
| API (GraphQL) | `@watchdog` | service-user token → ingestion + chat critical path |
| API (GraphQL) | `@smoke` | scope-management, generate API token, broader API checks |
| Public SDK | `@smoke` | ingestion retrieval: an ingested document comes back, asked of each index separately |
| API (GraphQL) | `@smoke @conduct` | Conduct: code runs in the sandbox, the workspace persists across turns, a generated file is stored |
| Browser (Chromium) | `@smoke @conduct` | Conduct: the answer renders a code-execution card |
| API + Public SDK | load | five scenarios under a driven arrival rate — `load/*.js`, run by k6, not Playwright |

## Load test

Five suites measure how long the platform takes under a fixed arrival rate:
`chat`, `ingestion`, `retrieval`, `agent` and `model`. k6 rather than
Playwright, because Playwright's parallelism is workers rather than arrival
rate and it has no percentile machinery.

`chat` gates release publication; the other four are driven by the quarterly
run through the `suite` input on `load-test.yaml`. The pass rule, the driven
load and the cost per run are in
[`docs/load-testing.md`](../docs/load-testing.md).

```bash
set -a; . ./.env; set +a       # k6 reads the process environment, not .env
k6 run load/chat.js            # or ingestion, retrieval, agent, model
```

`retrieval` and `model` authenticate as a public-API caller rather than with
the service-user token, so they need `PUBLIC_API_*` set; `model` also needs
`LOAD_MODEL` and `LOAD_MODEL_API_KEY`. Each suite names what it is missing
rather than driving load against nothing.

It shares the `e2e-aws-suite` concurrency group with the Playwright suites:
one tenant and one test user cannot serve two at once, and a competing suite
would distort the latency being measured.

## Known failure: ingestion (sbx, as of 2026-11-23)

Every ingestion test fails, for two unrelated reasons. Neither is a fault in the
tests.

**Indexing.** The blueprint's vector database requires an API key; the
application release deployed here has no setting for one, so its calls are
rejected and the worker dead-letters the message before any indexer runs. The
key is present in the pod environment — nothing reads it. Either the
application gains that setting, or the vector database's `service_api_key`
comes back off until it does.

**Full-text search.** The ingestion role granted index privileges but no
cluster privilege, so the search client's `HEAD /` startup ping returned 403 and
it never registered its full-text adapter — `FULL_TEXT` searches returned 500
with *"Search adapter ELASTICSEARCH not found"*. Fixed by granting the single
action `cluster:monitor/main`; the retrieval test is what keeps it fixed.

A timeout from `waitForIngestionFinished` prints the states it saw and the
command that shows the worker's own error, which is where the reason lives.
Today that reads `QUEUED -> INGESTION_CHUNKING -> not-visible`: the content is
rolled back and deleted when the indexer fails, which is why looking it up
afterwards returns nothing rather than a failed state.

## Prerequisites on your tenant

1. A **dedicated testing organisation** (do not use a real customer org).
2. A **normal user** in that org for browser login (`TEST_USER` / `PASSWORD`).
3. A **Zitadel service account** (client-credentials) for API tests
   (`SERVICE_USER_CLIENT_ID` / `SERVICE_USER_CLIENT_SECRET`), plus the app
   **project id** (`ZITADEL_UNIQUE_APP_PROJECT_ID`).
4. For the `@conduct` tests: Conduct enabled (assistants-core `sandboxConfig`, with
   the SandboxTemplate it names synced), and both users allowed to create spaces.
   The tests create Conduct spaces on the deployment's own Conduct defaults. The
   default Claude model must be one your LiteLLM serves; otherwise set
   `CONDUCT_MODEL`. A cold sandbox can take minutes, so each turn waits up to
   six.

## Run locally

```bash
cd e2e
npm ci
npx playwright install chromium
cp .env.example .env      # then fill in the blanks
npm run test:watchdog     # critical path (browser + api)
npm run test:smoke        # broader coverage
npm run test:conduct      # only the Conduct sandbox checks
npm run test:browser      # only UI tests
npm run test:api          # only API tests
npm test                  # everything
npm run report            # open the last HTML report
```

Config is env-driven (see `config.ts`): set `BASE_DOMAIN` and the sibling hosts
(`api.<base>`, `id.<base>`) are derived automatically; override individual URLs
only if your DNS differs.

### Changing a dependency

`package-lock.json` is committed and CI installs from it with `npm ci`, so a
dependency change has to update the lock:

```bash
npm install --package-lock-only --ignore-scripts
```

`.npmrc` sets `min-release-age=7`, so npm will not resolve a version published
in the last seven days. **That is enforced only by npm 11.10.0 and later** —
older npm ignores the setting without saying so and would quietly relock
against a release made minutes ago. `package.json` declares the floor in
`engines`, so npm warns when you are below it.

## Run in CI (your fork)

Two workflows under `.github/workflows/`:

- `e2e-watchdog.yaml` — watchdog (browser + API), every 5 minutes through the
  day and hourly overnight, plus dispatch.
- `e2e-smoke.yaml` — smoke (browser + API), weekday mornings, plus dispatch.

A fork that does not want the timers can delete the `schedule` blocks; both
workflows still run on `workflow_dispatch`.

No tenant credentials live in this repo. Each job assumes the GitHub OIDC role
from `01-bootstrap` (`secrets.AWS_ROLE_ARN` — an ARN, not a credential) with no
static keys, then reads a single JSON secret from AWS Secrets Manager and masks
every value before exporting it.

The secret is `manual-e2e-aws-credentials` in the bootstrap account, hand-managed
and deliberately outside Terraform (same convention as
`manual-zitadel-scope-mgmt-pat`). Its JSON keys become environment variables, so
it must contain `BASE_DOMAIN`, `TEST_USER`, `ZITADEL_UNIQUE_APP_PROJECT_ID`,
`SERVICE_USER_CLIENT_ID`, `PASSWORD` and `SERVICE_USER_CLIENT_SECRET`. Any other
key is exported too — add `SLACK_WEBHOOK_URL` to enable the failure alert.

`scripts/setup-e2e-user.sh <env> <pat>` creates both principals in the customer
organization, grants them the project, and writes this secret directly — no
credential touches the disk. Run it after `scripts/setup-zitadel.sh`, which
creates the project and roles but not these two users.

Create or rotate it by hand from a populated `e2e/.env` with:

```bash
aws secretsmanager create-secret --region "$AWS_REGION" \
  --name manual-e2e-aws-credentials --secret-string file://creds.json
# later rotations: put-secret-value --secret-id manual-e2e-aws-credentials
```

A fork points `AWS_ROLE_ARN` at its own OIDC role, sets the `AWS_REGION` repository
variable when it deploys outside `us-east-1`, and creates the same secret in
its own account. The role already carries `secretsmanager:*` via the bootstrap
deploy policy, so no extra IAM is needed.

## Relationship to the internal QA suite

These flows are a self-contained reimplementation of the canonical Playwright
suite that Unique's QA team maintains internally for cross-tenant regression.
This copy is intentionally small and dependency-free so anyone running Unique on
AWS can validate their own deployment.
