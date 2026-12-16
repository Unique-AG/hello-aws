# 06-applications — ArgoCD-Managed Applications

ArgoCD-managed Kubernetes applications on EKS. This layer is a **forkable template** —
the `main` branch contains `<PLACEHOLDER>` tokens that are replaced with real values
on the deployment branch. Each environment has its own folder (`sbx/`, `prod/`, etc.)
so a single `deploy` branch supports multiple environments.

## Quick Start

```bash
# 1. Fork the repository
# 2. Create the deployment branch
git checkout -b deploy

# 3. Create instance configuration for your environment
cp 06-applications/instance-config.yaml.template 06-applications/sbx/instance-config.yaml
# Edit sbx/instance-config.yaml with your values (targetRevision: deploy)

# 4. Apply configuration (replaces placeholders in sbx/ only)
cd 06-applications
./scripts/configure-instance.sh sbx
./scripts/validate-instance.sh sbx    # confirm no placeholders remain

# 5. Commit and push
cd ..
git add -A && git commit -m "configure: apply sbx instance values"
git push -u origin deploy

# 6. Give every secret a value
#    Terraform creates the secrets and fills in the ones it knows. The rest are
#    credentials, which cannot live in state. Nothing starts without them.
cd 06-applications
cp secrets-sources.yaml.template sbx/secrets-sources.yaml
# Point each entry at your credential store, then:
./scripts/seed-secrets.sh sbx
./scripts/seed-secrets.sh sbx --check   # confirm none were missed

# 7. Mirror the third-party artifacts no reachable registry carries
#    Run the "[img] Mirror third-party artifacts" workflow in your fork against
#    the branch you are deploying — it reads mirror-artifacts.yaml from the ref
#    it runs on, so a run on main copies nothing added only to deploy. Let it
#    finish: apps listed there cannot start until it has, and on a first
#    bring-up nothing has pushed to a deploy branch yet to trigger it. It
#    assumes the fork's AWS_ROLE_ARN secret, the OIDC role from 01-bootstrap,
#    since it writes to your ECR.

# 8. Bootstrap ArgoCD
helmfile -e sbx -f argo-bootstrap.yaml.gotmpl sync
```

A new entry is only a declaration until the workflow copies the image, so the
mirror runs itself: a push to a `deploy/**` branch that changes
`mirror-artifacts.yaml` triggers it, and the sbx deploy calls it on every apply.
Both are idempotent — a copy already at the declared digest is skipped. Dispatch
it by hand only for a branch neither covers, such as a first bring-up.

The push trigger matches `deploy/**`, but the role only trusts the branches
`01-bootstrap` names as OIDC subjects. A new deploy branch has to be added there
first, or the run starts and fails at the credentials step.

`scripts/check-mirror-coverage.py` fails a pull request that names an image
under `mirror/` with an explicit tag the list does not declare. A reference that
takes the chart's default tag is reported as unchecked: that tag is visible only
after rendering, so bumping such a chart still needs the list checked by hand.

`seed-secrets.sh --check` writes nothing and exits non-zero while any required
secret is still empty, so it also answers "was this environment ever seeded?"
long after the fact.

One inventory entry is not a constant. `05-compute` names the ACR pull-through
credential after `acr_registry_url` and creates no secret at all when that is
empty, so `secrets.yaml` writes the target as
`ecr-pullthroughcache/${acr_registry_url}` and the script resolves it from the
root `common.auto.tfvars` — the same file Terraform reads. An installation that
sets no registry has that entry skipped rather than reported missing. If the
tfvars file is absent the run stops: empty means there is nothing to seed,
absent means we cannot tell, and guessing would skip a required credential.

## Seeding from CI

Step 6 above is the workstation route. The deploy workflow runs the same script
on every apply, and for a deployment to be reconstructible from this repository
it has to be able to do the whole of it — including the secrets whose values
come from outside, which it can only fetch if it is told where they live and
given something to authenticate with.

Both travel in one Secrets Manager secret, `ci-credential-store`, created by
`04-data-and-ai` and filled in by hand once.

**On an installation that is already running, apply `05-compute` before
writing the value.** The secret carries this installation's
`product:Environment` tag like everything else its layer creates, and the
in-cluster reader's grant is scoped by that tag; what excludes this one secret
is a deny `05-compute` adds to that role. Until the deny lands, a value here is
readable in-cluster. On a fresh account the question does not arise:
`05-compute` creates that role and the deny in the same apply, so it never
exists without it.

```json
{
  "service_account_token": "<credential-store token>",
  "sources_yaml": "sources:\n  acr:\n    username: \"op://<VAULT>/<ITEM>/username\"\n    ..."
}
```

- `sources_yaml` is the content of `<env>/secrets-sources.yaml`, the file step 6
  asks you to write. It names locations in the store rather than holding values.
  It lives here rather than in the repository so that no single deployment's
  vault layout is committed to a forkable template.
- `service_account_token` is read into the job's environment as
  `OP_SERVICE_ACCOUNT_TOKEN`. Scope the account to read-only on the one vault
  holding the items `sources_yaml` names, and nothing else. It is needed only
  when `sources_yaml` holds `op://` references: leave the key out on the
  pre-resolved route below and the job runs without it.

Nothing is stored on the GitHub side. The deploy role already reads Secrets
Manager, so the credential stays behind the same branch-scoped OIDC boundary as
the rest of the deployment instead of becoming a repository secret that every
other workflow could also read.

With `ci-credential-store` absent the job still runs, and what follows depends
on the environment:

- **Already seeded.** The required external secrets — `acr-credentials` and
  `argocd-github-app` — hold values, so nothing probes their sources. The job
  seeds whatever is still empty and can be generated, asserts the inventory,
  and warns. A safe state to sit in until the secret exists.
- **Not yet seeded.** One of those two is empty, its source cannot be read, and
  the run stops before writing anything rather than leave an environment half
  seeded. A first deploy needs `ci-credential-store` in place.

### The first deploy with ACR

`05-compute` creates the `acr-credentials` container and, in the same apply, the
ECR pull-through rules that read it — so on a fresh account that apply fails
after creating the container but before anything can fill it (see
`05-compute/README.md`). The seeding job therefore runs **after** compute but is
not gated on compute succeeding: gating on success would leave the credential
permanently unwritable, because every rerun fails at the same point.

From nothing, with ACR configured, that is four steps rather than two:

1. **Deploy.** `04-data-and-ai` creates `ci-credential-store` empty,
   `05-compute` creates the cluster and the `acr-credentials` container and
   fails at the ECR rules, and seeding finds no store. Red.
2. **Fill `ci-credential-store`** as above. The reader role now exists with the
   deny already on it, so there is no window to mind.
3. **Deploy.** Compute fails again — `acr-credentials` is still empty when it
   runs — but seeding now writes it. Red.
4. **Deploy.** Compute succeeds.

Write `acr-credentials` yourself and steps 3 and 4 become one: step 6's
workstation route, or `scripts/deploy-with-acr.sh compute <env>` run from the
repository root — that wrapper is not in this directory's `scripts/`. On an
installation whose store is already populated only steps 3 and 4 apply — the
deploy goes red at compute with the credential written, and the next converges.

### Proving it still works

A seeded environment passes `--check` whether or not the store is reachable,
because `--check` only probes a source when the secret it fills is empty. The
last step of the job therefore runs:

```bash
./scripts/seed-secrets.sh <env> --verify-sources
```

which resolves every source `sources_yaml` names, writes nothing, and exits
non-zero if any of them fails. It is the step that answers "could this
environment be rebuilt from the store today?", and it is the reason an expired
token or a moved vault item is found on the next deploy rather than during a
recovery.

An optional secret left out of `sources_yaml` is a choice and passes. One that
is named and does not resolve fails, here only: a seeding run still warns and
carries on, so a secret it may legitimately leave empty cannot stop it.

### Pointing it at a different store

`resolve_ref()` sends a reference beginning with `op://` to the 1Password CLI
and **returns anything else unchanged**. That fallback is a literal value, not
a second reference syntax: put another store's references in `sources_yaml`
without doing anything else and seeding writes the reference text into Secrets
Manager as though it were the credential. Installing that store's client does
not change this, because nothing calls it.

Two routes, then:

- **Resolve before the job.** Build `sources_yaml` with the values already in
  it, and leave `service_account_token` out — nothing resolves a reference on
  this route. Nothing in the script changes, and the credential store is
  whatever produced that content. Note what this costs: the job writes `sources_yaml`
  into the checkout for the script to read, so on this route the values sit on
  the runner's disk until the job's last step deletes them. References do not.
- **Teach the resolver.** Add a branch to `resolve_ref()` for the new scheme
  that invokes the client and returns non-zero when it cannot read a
  reference. The non-zero matters: `read_external` turns it into a preflight
  problem, and without it an unreadable reference becomes a literal again.

## Branch Model

| Branch | Purpose | Contains |
|--------|---------|----------|
| `main` | Forkable template | `<PLACEHOLDER>` tokens — never deployed directly |
| `deploy` | Deployment branch | Real values per env folder — ArgoCD watches this branch |
| `feat/*` | Feature/PR branches | Merge to `main` via PR train |

Each environment folder (`sbx/`, `prod/`) is configured independently:
1. Fork repo — `main` has placeholders
2. `git checkout -b deploy`
3. `cp instance-config.yaml.template sbx/instance-config.yaml` — fill in real values
4. `./scripts/configure-instance.sh sbx` — replaces placeholders in `sbx/` only
5. Commit to `deploy` branch — ArgoCD watches it

Adding a second environment (e.g. `prod/`):
1. Copy `sbx/` to `prod/` on the `deploy` branch
2. `cp instance-config.yaml.template prod/instance-config.yaml` — fill in prod values
3. `./scripts/configure-instance.sh prod` — replaces placeholders in `prod/` only
4. Each cluster's ArgoCD points to its own env folder via ApplicationSet paths

## Configuration Reference

All parameters in `<env>/instance-config.yaml`:

| Parameter | Token | Description |
|-----------|-------|-------------|
| `github.repoURL` | `<GITHUB_REPO_URL>` | Fork's GitHub URL |
| `github.targetRevision` | `<GIT_TARGET_REVISION>` | Deployment branch name (e.g. `deploy`) |
| `domain.base` | `<DOMAIN_BASE>` | Base domain (e.g. `sbx.example.com`) |
| `domain.api` | `<DOMAIN_API>` | API domain (e.g. `api.sbx.example.com`) |
| `domain.identity` | `<DOMAIN_IDENTITY>` | Identity provider domain (e.g. `id.sbx.example.com`) |
| `domain.argocd` | `<DOMAIN_ARGOCD>` | ArgoCD UI domain (e.g. `argo.sbx.example.com`) |
| `domain.dnsZone` | `<DNS_ZONE>` | DNS zone for cert-manager (e.g. `example.com`) |
| `aws.region` | `<AWS_REGION>` | AWS region (e.g. `us-east-1`) |
| `aws.hostedZoneID` | `<AWS_HOSTED_ZONE_ID>` | Route 53 hosted zone ID |
| `aws.kms.keyArn` | `<KMS_KEY_ARN>` | KMS key ARN for EBS encryption |
| `aws.ecr.primary.accountId` | Part of `<ECR_REGISTRY_PRIMARY>` | ECR account for app images |
| `aws.ecr.primary.prefix` | Part of `<ECR_REGISTRY_PRIMARY>` | ECR repository prefix |
| `aws.ecr.thirdParty.accountId` | Part of `<ECR_REGISTRY_THIRDPARTY>` | ECR account for infra images |
| `aws.ecr.thirdParty.prefix` | Part of `<ECR_REGISTRY_THIRDPARTY>` | ECR repository prefix |
| `zitadel.projectId` | `<ZITADEL_PROJECT_ID>` | Zitadel project ID |
| `zitadel.clientId` | `<ZITADEL_CLIENT_ID>` | Zitadel client ID |
| `zitadel.orgId` | `<ZITADEL_ORG_ID>` | Zitadel organization ID |

## Directory Structure

```
06-applications/
├── argo-bootstrap.yaml.gotmpl      # Helmfile: bootstraps ArgoCD + ApplicationSets
├── instance-config.yaml.template    # Configuration template (copy into env dir)
├── scripts/
│   ├── configure-instance.sh        # Replace placeholders (env-scoped)
│   ├── validate-instance.sh         # Verify no placeholders remain (env-scoped)
│   ├── seed-secrets.sh              # Give every secret a value (reads the
│   │                                #   initialised data-layer backend; check it
│   │                                #   matches <env> before using --force)
│   ├── validate.sh                  # YAML lint, shellcheck, value-file refs,
│   │                                #   placeholders — not a rendered manifest
│   └── test-charts.sh               # Lint, render and verify the vendored charts
├── defaults/                        # Base app configurations (env-independent)
│   ├── ai-services/
│   ├── backend-services/
│   └── web-apps/
└── sbx/                             # Environment-specific configuration
    ├── instance-config.yaml         # (gitignored) Real values for this env
    ├── apps/
    │   ├── system/                   # System app specs (24 apps)
    │   ├── chat/                     # Chat app specs (22 apps)
    │   └── conduct/                  # Conduct sandbox app specs (6 apps)
    ├── charts/
    │   ├── backend-service/          # Local Helm chart for backend services
    │   └── web-app/                  # Local Helm chart for web apps
    └── value-overlays/
        ├── _common.yaml              # Shared values (ECR registry)
        ├── argo/                     # ArgoCD + ApplicationSet values
        ├── cert-manager/             # cert-manager + ClusterIssuer
        ├── external-secrets/         # ESO + ClusterSecretStore + app secrets
        ├── kong/                     # Kong controller, gateway, ingress, plugins
        ├── storage-class/            # gp3 and EFS StorageClasses
        ├── reloader/                 # Stakater Reloader
        ├── aws-lb-controller/        # AWS Load Balancer Controller
        ├── keda/                     # KEDA autoscaler
        ├── elasticsearch/            # Elasticsearch
        ├── rabbitmq-operator/        # RabbitMQ Cluster Operator
        ├── rabbitmq/                 # RabbitMQ cluster instance
        ├── qdrant/                   # Qdrant vector database
        ├── litellm/                  # LiteLLM proxy (LLM gateway)
        ├── zitadel/                  # Zitadel identity provider
        ├── conduct/                  # Conduct sandbox templates and gateway
        ├── kata-deploy/              # Kata Containers runtime
        ├── observability/            # Prometheus, Loki, Tempo, Alloy
        ├── ai-services/              # AI service values
        ├── backend-services/         # Backend service values
        └── web-apps/                 # Web app values
```

## ArgoCD Bootstrap

Bootstrap ArgoCD and ApplicationSets on the deployment branch:

```bash
cd 06-applications
helmfile -e sbx -f argo-bootstrap.yaml.gotmpl sync
```

This deploys:
1. **ArgoCD** (`argo/argo-cd` chart) — GitOps controller, admin-only access (no SSO)
2. **ApplicationSets** (`argo/argocd-apps` chart) — three ApplicationSets that discover apps from Git:
   - `system` — watches `sbx/apps/system/*.yaml`
   - `chat` — watches `sbx/apps/chat/*.yaml`
   - `conduct` — watches `sbx/apps/conduct/*.yaml`

ArgoCD UI is accessible at `https://<DOMAIN_ARGOCD>` (admin password from initial secret).

### When an app depends on a CRD another app installs

Every app syncs automatically (`autoSync: true` in its spec), and the ApplicationSets
order resources *within* an Application but not the Applications themselves. An app that
applies a custom resource can therefore run before the operator that registers its kind —
`rabbitmq-chat` before `rabbitmq-operator`, `sbx-templates` before `agent-sandbox-controller`.

The sync policy retries five times over roughly 5m45s, which covers an operator starting
from cold. Past that the retries are spent, and Argo CD does **not** re-drive a failed sync
for the same revision — `selfHeal` does not rescue it either. The app stays `Failed` even
once the CRD exists.

On a first bootstrap, check for this and resync by hand if needed. Wait for the CRD to be
`Established` rather than for the operator pod — the pod is ready before the kind is
registered, and a resync in that gap fails the same way:

```bash
kubectl get applications -n unique | grep -v Synced

# --for=create first: waiting on a condition of a CRD that does not exist yet
# returns NotFound immediately instead of waiting for it.
kubectl wait --for=create --timeout=5m \
  crd/rabbitmqclusters.rabbitmq.com \
  crd/sandboxtemplates.extensions.agents.x-k8s.io &&
  kubectl wait --for=condition=Established --timeout=5m \
    crd/rabbitmqclusters.rabbitmq.com \
    crd/sandboxtemplates.extensions.agents.x-k8s.io &&
  argocd app sync rabbitmq-chat sbx-templates   # or Sync in the UI
```

A later push to the deploy branch also clears it, since a new revision starts a fresh sync.

## Application Categories

### System Applications (24)

| App | autoSync | Description |
|-----|----------|-------------|
| agent-sandbox-controller | false | Agent Sandbox controller for Conduct sandboxes |
| alloy | false | Grafana Alloy — telemetry collection |
| argocd | false | ArgoCD self-management |
| aws-lb-controller | true | AWS Load Balancer Controller (NLB/ALB provisioning) |
| aws-pim-rbac | true | Kubernetes profiles the PIM roles bind to — read access for all three, plus cordon, drain, pod delete and scale for the platform and infrastructure roles; no secrets and no pod logs |
| cert-manager | true | TLS certificate management with Route 53 DNS-01 validation |
| eck-operator | true | Elastic Cloud on Kubernetes operator |
| es-ingestion | false | Elasticsearch cluster backing ingestion search |
| external-secrets | false | AWS Secrets Manager integration (ClusterSecretStore + app secrets) |
| gateway-api-crds | false | Gateway API CRDs (required by Kong) |
| kata-deploy | false | Kata Containers runtime for peer-pod sandboxes |
| karpenter | true | Node provisioning for the general pools; the Kata sandbox hosts stay on a managed node group |
| keda | true | Event-driven autoscaling (ServerSideApply for CRDs) |
| kong | false | API gateway — controller, gateway, CRDs, plugins, ingress |
| kube-prometheus-stack | false | Prometheus, Alertmanager and Grafana |
| priority-classes | true | The platform and product PriorityClass objects (CA 9.4) |
| loki | false | Log aggregation |
| rabbitmq-operator | false | RabbitMQ Cluster Operator |
| reloader | true | Automatic pod restart on ConfigMap/Secret changes |
| sbx-namespace | false | The `sbx` namespace that sandboxes run in |
| storage-class-efs | true | EFS StorageClass (ReadWriteMany volumes) |
| storage-class-gp3 | true | gp3 StorageClass for EBS CSI Driver |
| tempo | false | Distributed tracing backend |
| zitadel | false | Identity provider (ExternalSecrets for DB credentials) |

### Chat Applications (22)

All chat apps have `autoSync: true`, so a merged change to any of them reaches the cluster without a manual sync. They include:

**Backend Services:** scope-management, chat, ingestion, ingestion-worker, ingestion-worker-chat,
app-repository, configuration, event-socket, speech, webhook-scheduler, webhook-worker,
client-insights-exporter

**AI Services:** assistants-core, ingestor

**Web Apps:** chat, admin, knowledge-upload, theme

**Data:** rabbitmq (cluster instance), rabbitmq-tls (the broker's certificates), qdrant
(vector database), litellm (LLM gateway + embedding proxy)

### Conduct Applications (6)

Sandboxed code execution for Conduct spaces; all deploy into the `sbx` namespace.

| App | autoSync | Description |
|-----|----------|-------------|
| conduct-foundation | false | Conduct foundation resources |
| peer-pods | false | Peer-pods cloud-api-adaptor and controller |
| sbx-ecr-pull | false | ECR pull credentials for the sandbox namespace |
| sbx-gateway | false | Sandbox gateway |
| sbx-templates | false | Sandbox templates (peer-pod backed) |
| sbx-templates-fargate | false | Sandbox templates (Fargate backed) |

## LiteLLM — Bedrock Model Configuration

LiteLLM proxies all LLM and embedding traffic through AWS Bedrock. Models are configured
in `value-overlays/litellm/litellm.yaml` under `proxy_config.model_list`.

**Chat/completion models** use the region's cross-region inference profiles directly. The
prefix (`us`, `eu` or `apac`) is `aws.bedrock.geoPrefix` in `instance-config.yaml`:
```yaml
model: bedrock/<BEDROCK_GEO_PREFIX>.anthropic.claude-opus-5-5
```

The fleet is frontier-only: Claude Opus 5.5 and the three GPT-6 tiers — Astra (most capable),
Sol (agentic and coding work) and Luna (high-volume tasks). Each is served twice — as
`anthropic-claude-*` / `openai-gpt-*`, the names Unique's model lists and Conduct spaces use, and
under its native vendor ID (`claude-opus-5-5`, `gpt-6-astra`, ...), because Claude Code in a Conduct
sandbox calls its sub-agents and background tasks by those IDs. Both names share one YAML anchor.

Every model in the fleet rejects `temperature` and `top_p`, so each entry drops them.

**Embedding models** require an application inference profile because:
1. Cohere Embed v4 requires an inference profile for on-demand invocation
2. LiteLLM's provider mapping (`model.split(".")[0]`) breaks with a geo prefix (`us.*`, `eu.*`) for embeddings

The workaround uses `model` for provider mapping and `model_id` for the Bedrock API call:
```yaml
- model_name: text-embedding-cohere-embed-v4
  litellm_params:
    model: bedrock/cohere.embed-v4:0                    # provider mapping -> "cohere"
    model_id: arn:aws:bedrock:<AWS_REGION>:<AWS_ACCOUNT_ID>:application-inference-profile/<PROFILE_ID>
    aws_region_name: <AWS_REGION>
```

The application inference profile wraps the region's `<geo>.cohere.embed-v4:0` system profile
(see `bedrock_geo_prefix`) and is created in `04-data-and-ai/terraform/bedrock.tf`. The `model_id` ARN is environment-specific
and must be set per deployment.

**After changing `model_list`, refresh the endpoint definitions.** The
`azure-openai-endpoint-definitions` secret is derived from this overlay, but `seed-secrets.sh`
skips a secret that already has a value, so chat keeps advertising the old names — including ones
LiteLLM no longer serves. Refresh just that secret, so unrelated credentials are not rotated:

```bash
# The env argument selects the overlay, not the backend: the script reads
# `terraform output` from 04-data-and-ai/terraform as it is currently
# initialised. Confirm it points at the environment you mean, or --force
# writes another environment's secret.
terraform -chdir=04-data-and-ai/terraform init -reconfigure \
  -backend-config=environments/<env>/backend-config.hcl
terraform -chdir=04-data-and-ai/terraform output -raw aws_region   # sanity check

./scripts/seed-secrets.sh <env> --only azure-openai-endpoint-definitions --force
```

The new value does not reach chat immediately: `chat-secrets` has
`refreshInterval: 1h`, so until it re-syncs chat still advertises the old names. Force it with
`kubectl annotate externalsecret chat-secrets -n unique force-sync=$(date +%s) --overwrite`;
the reloader restarts the deployment once the Secret changes.

**Key settings:**
- `drop_params: true` — silently drops unsupported parameters (e.g. `encoding_format: 'float'`)
- Image tag is pinned explicitly (not tied to chart version)

## Pod Identities

Workloads that require AWS EKS Pod Identity (pre-provisioned in `05-compute/terraform/iam.tf`):

### System

| Service Account | Namespace | AWS Access | Purpose |
|----------------|-----------|------------|---------|
| `cert-manager` | unique | Route 53 | DNS-01 certificate validation |
| `external-secrets` | unique | Secrets Manager + KMS | Secret retrieval |
| `ebs-csi-controller-sa` | kube-system | EBS | Volume provisioning (EKS addon, not ArgoCD-managed) |
| `efs-csi-controller-sa` | kube-system | EFS | ReadWriteMany volume provisioning (EKS addon) |
| `kube-prometheus-stack-prometheus` | unique | Managed Prometheus | Metric remote-write |
| `kube-prometheus-stack-grafana` | unique | Managed Prometheus + CloudWatch | Metric and log queries |
| `loki` | unique | S3 + KMS | Log chunk storage |
| `tempo` | unique | S3 + KMS | Trace storage |

### Chat

| Service Account | Namespace | AWS Access | Purpose |
|----------------|-----------|------------|---------|
| `assistants-core` | unique | Bedrock, S3, Secrets Manager | LLM inference + AI data storage |
| `litellm` | unique | Bedrock | Unified LLM proxy (Claude via Bedrock) |
| `backend-service-ingestion` | unique | S3 | Document upload and storage |
| `backend-service-ingestion-worker` | unique | Bedrock, S3 | AI-powered document processing |
| `backend-service-speech` | unique | Transcribe | Speech-to-text |

> **Note:** The chat backend service uses static S3 credentials (IAM user, not Pod Identity) stored
> in Secrets Manager, required by the S3BucketStrategy pattern. Defined in
> `04-data-and-ai/terraform/iam-s3-access.tf`.

## Adding a New Workload

1. **Create app spec** in `sbx/apps/system/` or `sbx/apps/chat/`:
   ```yaml
   spec:
     name: my-service
     autoSync: false
     sources:
       - repoURL: '<GITHUB_REPO_URL>'
         targetRevision: <GIT_TARGET_REVISION>
         ref: values
       - chart: my-chart
         repoURL: https://charts.example.com
         targetRevision: 1.0.0
         helm:
           releaseName: my-service
           valueFiles:
             - $values/06-applications/sbx/value-overlays/my-service/values.yaml
   ```

2. **Create values file** in `sbx/value-overlays/my-service/values.yaml`

3. If needed, add **default values** in `defaults/` (environment-independent config)

4. Commit to deployment branch — ApplicationSet auto-discovers the new app

## Scripts Reference

| Script | Purpose |
|--------|---------|
| `scripts/configure-instance.sh <env>` | Replace `<PLACEHOLDER>` tokens with real values from `<env>/instance-config.yaml`. Only modifies files under `<env>/`. Idempotent — tracks applied state in `<env>/.instance-applied.yaml`. |
| `scripts/validate-instance.sh <env>` | Verify no placeholder tokens remain in `<env>/` YAML files. Exit 0 = clean, exit 1 = tokens found. |
| `scripts/test-charts.sh [--update]` | Lint and render every chart under `charts/`, diff the result against the committed output in `charts/.golden/`, and verify each packaged subchart still matches its source. `--update` rewrites the golden files after an intended change. Exit 0 = matches, exit 1 = drifted. Runs in CI on every chart or overlay change. |
