# Security Baseline

This document is the single source of truth for all suppressed security scanner findings and sandbox (sbx) environment relaxations across the hello-aws landing zone. Each suppression includes rationale and, where applicable, the corresponding Service Control Policy (SCP) recommendation to enforce the production baseline.

This is a living document. Security posture is being hardened on an ongoing basis as the platform matures. Suppressions are reviewed regularly and removed as fixes are implemented. The goal is zero suppressions — every entry here represents either an AWS API limitation or a deliberate, risk-accepted trade-off with a compensating control.

## Suppressed Scanner Findings

Trivy suppressions live in [`.trivyignore.yaml`](../.trivyignore.yaml) at the repository
root, keyed by `AVD-` rule id and scoped to the files they apply to. Checkov suppressions
are inline `#checkov:skip=` comments on the resource. Both point back here for rationale.

### 01-bootstrap

#### Checkov

| Rule | Resource | Rationale |
|---|---|---|
| CKV_AWS_109 | `aws_kms_key.terraform_state` | KMS key policy grants root account permissions management to prevent lockout — required for key administration |
| CKV_AWS_111 | `aws_kms_key.terraform_state` | KMS key policy grants root account write access to manage key lifecycle — required for key administration |
| CKV_AWS_356 | `aws_kms_key.terraform_state` | KMS key policy uses `Resource: *` which is self-referential (refers to the key itself, not all resources) |
| CKV_AWS_107, CKV_AWS_108, CKV_AWS_109, CKV_AWS_110, CKV_AWS_111, CKV_AWS_356 | `aws_iam_policy_document.pipeline_read`, `aws_iam_policy_document.pipeline_write` | The role CI assumes to apply every layer. Its actions are now named rather than service wildcards, but the checks still fire: the write set necessarily includes permissions management, and both statements use `Resource: "*"` because the role creates the roles, keys and buckets it then manages, so no ARN exists to name at plan time. Surfaced only once the gate began scanning `use_oidc`-gated resources. **Compensating controls:** assumable solely via GitHub OIDC, and only for a push to `main` or the deploy branch of this repository — there is no `pull_request` subject, which is what makes "every apply runs from a reviewed, merged commit" true rather than intended. No long-lived credentials. A separate read-only plan role holds the read set and is never attached the writes. **Remediation:** resource-level scoping where AWS supports it, starting with `iam:PassRole`; then per-layer roles, so a compromised workflow cannot reach the whole account. |
| CKV_AWS_144 | `aws_s3_bucket.terraform_state`, `aws_s3_bucket.access_logs` | Cross-region replication intentionally not enabled. The landing zone is single-region by design (one AWS region per workload account) — terraform state lives in the same region as the resources it manages, and access logs trace activity in the same region. CRR would double storage cost and add a second-region IAM/KMS surface without giving Terraform a usable failover (state file conflicts during a region-loss recovery would block apply anyway). DR posture for state is point-in-time restore via S3 versioning + KMS-encrypted snapshots, not active-active. **Re-evaluate if multi-region becomes a requirement.** |
| CKV2_AWS_62 | `aws_s3_bucket.terraform_state`, `aws_s3_bucket.access_logs` | S3 Event Notifications intentionally not configured. Both buckets are write-many/read-rarely storage destinations: terraform state is read by `terraform init/plan/apply` only, and access logs are written by S3 itself. Neither has a downstream event consumer (no Lambda, SQS, SNS, EventBridge wiring would trigger meaningful work on object events). Adding notifications would surface `ConfigurationNotFound` warnings and incur API/event costs without observable signal. CloudTrail data events provide audit-grade visibility if needed. |

### 03-infrastructure

#### Trivy

| Rule | Severity | Resource | Rationale |
|---|---|---|---|
| AVD-AWS-0104 | CRITICAL | `aws_security_group.github_runners` | Runners require HTTPS (443) egress to `0.0.0.0/0` for GitHub API and package registries; scoped to port 443 only |

#### Checkov

| Rule | Resource | Rationale |
|---|---|---|
| CKV_AWS_91 | `aws_lb.cloudfront`, `aws_lb.ingress_nlb` | Access logging deferred on both: it needs a dedicated S3 log bucket with an ELB write policy. For the internal CloudFront ALB, CloudFront's own access logs cover the same requests and give partial coverage. The ingress NLB has no such compensating log. **Remediation: provision the log bucket before production.** |
| CKV_AWS_290, CKV_AWS_355 | `aws_iam_role_policy.github_runners` | The ENI actions (`CreateNetworkInterface`, `DescribeNetworkInterfaces`, `DeleteNetworkInterface`, `Describe*`) are AWS's documented requirement for running CodeBuild inside a VPC and cannot be resource-scoped — the interfaces do not exist until the build starts. Log writes in the same policy **are** scoped, to this account's log groups. **Remediation:** add an `ec2:Subnet` / `ec2:AuthorizedService` condition on `CreateNetworkInterfacePermission` per AWS's VPC guidance. |
| CKV_AWS_61 | `aws_iam_role.connectivity_account` | The check fires on the account-root `Principal` and does not read `Condition`, so it reports on every conditioned cross-account trust. Root-plus-conditions is AWS's documented idiom for this: the actual constraints are `aws:PrincipalOrgID` and an `ArnLike` on `aws:PrincipalArn` restricted to `connectivity_account_principals`, which defaults to the single terraform-execution role pattern and rejects a bare `role/*` or `user/*` by variable validation. **Note:** because that list is computed, checkov cannot evaluate the policy and would report this check as passing — the skip is kept deliberately so the suppression stays visible rather than resting on a false pass. |
| CKV_AWS_150 | `aws_lb.ingress_nlb` | Deletion protection controlled by `var.alb_deletion_protection`; disabled in sandbox for fast teardown |
| CKV_AWS_290 | `aws_iam_role_policy.connectivity_transit_gateway` | EC2 Describe and transit gateway actions do not support resource-level constraints (AWS API limitation) |
| CKV_AWS_355 | `aws_iam_role_policy.connectivity_transit_gateway` | EC2 Describe and transit gateway actions require `Resource: *` (AWS API limitation) |
| CKV_AWS_356 | `aws_iam_policy_document.chatbot_notifications` | `DescribeAlarms` and `DescribeAlarmHistory` are restrictable for a metric alarm but not for a composite one: both API references state the permission must be scoped to `*`, or the operation returns nothing for a composite alarm. The alarm that notifies the Slack channel (`alb_user_path_error_budget`) is composite, so a narrower scope would leave the channel rendering a notification and none of its detail. What keeps this grant narrow is the named action list — these two reads and five metric reads — rather than the `Describe*`/`Get*`/`List*` the Chatbot documentation asks for. |
| CKV_AWS_338 | `aws_cloudwatch_log_group.vpc_flow_logs` | Retention is variable-driven per environment (7d sbx, 30d default, 365d prod) |
| — (migration) | `aws_ebs_encryption_by_default.recovery` | The resource is created only where `recovery-pairing.yaml` gives the Region a pair, because unpaired the `aws.recovery` provider aliases the home Region and two resources would own one account-wide setting. A paired installation moves cleanly: the `moved` block renames it to `[0]` with no API call. **An installation already deployed in an unpaired Region (`eu-central-2`, `eu-west-2`, `ap-southeast-1`) must run `terraform state rm aws_ebs_encryption_by_default.recovery` before applying this change.** The provider documents that removing the resource disables default EBS encryption, and the surviving `main` resource has no diff to re-enable it, so letting Terraform destroy it would leave new volumes unencrypted by default until a later apply. |
| CKV_AWS_394 | `aws_availability_zones.available` | The check asks for an explicitly pinned zone set. Zone IDs and names differ per account and Region, so pinning either would make the blueprint unportable. The set is bounded instead: the only consumer is `local.availability_zones = slice(..., 0, var.availability_zone_count)`, so how many zones are used is fixed by a variable rather than by what AWS returns. The list is also filtered to `opt-in-not-required`, which is the realistic way a new name could sort into the slice and move a subnet — a Local or Wavelength zone the account opts into later. A standard new zone takes the next letter and sorts after the ones in use. |
| CKV2_AWS_20 | `aws_lb.ingress_nlb` | The check looks for an HTTP-to-HTTPS redirect action, which only an application load balancer can perform. This is a network load balancer (`load_balancer_type = "network"`); its listeners forward at layer 4 and have no redirect action to configure. |
| CKV2_AWS_5 | `aws_security_group.alb_cloudfront`, `aws_security_group.ingress_nlb` | Both SGs are conditionally created (`count = var.enable_ingress_nlb ? 1 : 0`) and attached when active. Checkov's graph check evaluates each `count = 0` instantiation as orphaned because no resource references the (non-existent) SG, and surfaces `count = 1` cases when the dependent ALB/NLB declarations are also under the same `count`. Verified by inspection: `aws_lb.cloudfront[0]` and the ingress NLB target groups attach these SGs whenever `enable_ingress_nlb` is true. |
| CKV2_AWS_5 | `aws_security_group.workload` | The group carries no rules and exists so a rule in **03** or **04** can name an in-VPC workload client (CA 8.2); 03 and 04 cannot reference a group created in 05. It is attached to the node launch template in `05-compute/terraform/eks.tf`, which a scan of 03 alone cannot see. Same cross-layer blind spot as `aws_security_group.fargate_sandbox`, attached by a Kubernetes SecurityGroupPolicy in 06. |
| CKV2_AWS_5 | `aws_security_group.github_runners` | Attached to the CodeBuild project through `vpc_config.security_group_ids` (github-runners.tf). Checkov's graph check does not follow a CodeBuild VPC attachment, only EC2 instances and ENIs, so it reads the group as orphaned. Verified by inspection. |

### 04-data-and-ai

#### Checkov

| Rule | Resource | Rationale |
|---|---|---|
| CKV_AWS_162 | `aws_rds_cluster.postgres` | Zitadel uses password-based auth managed via AWS Secrets Manager (`manage_master_user_password`); Zitadel's Go database driver (`internal/database/postgres/pg.go`) hardcodes username/password auth with no extensibility point for IAM token-based auth |
| CKV_AWS_118 | `aws_rds_cluster_instance.postgres` | Enhanced monitoring deferred — requires a dedicated IAM role (trivial to create). CloudWatch metrics and Performance Insights provide baseline observability; Enhanced Monitoring adds OS-level metrics (process CPU, memory, disk I/O). **Remediation: add IAM role + `monitoring_interval` before production.** |
| CKV_AWS_31 | `aws_elasticache_replication_group.redis` | No AUTH token — risk accepted. Compensating controls: VPC isolation (isolated subnets), security group admits 6380 only from the workload group every node and pod ENI carries (`workload_security_group_id`, exported by 03), TLS enabled, KMS at-rest encryption. Residual risk: any process on a cluster node can execute Redis commands without authentication. **Remediation: evaluate RBAC or IAM auth for defense-in-depth before production.** |
| CKV_AWS_273 | `aws_iam_user.s3_access` | Chat service `S3BucketStrategy` (Node.js `@unique-ag/chat`) uses a non-standard S3 client requiring explicit access keys; AWS SDK default credential chain (IRSA/Pod Identity) not supported by this client. Compensating controls: keys stored in Secrets Manager with KMS encryption, IAM policy scoped to specific S3 buckets and KMS key. **Technical debt: evaluate migrating to an AWS SDK-compatible client to enable Pod Identity.** |
| CKV_AWS_18 | `aws_s3_bucket.observability`, `aws_s3_bucket.application_data`, `aws_s3_bucket.ai_data` | Per-bucket S3 access logging would create a per-bucket access-logs companion (each itself failing CKV_AWS_18 → chicken-egg). Audit signal is provided by **CloudTrail S3 data events** at the org level, which captures object-level read/write API calls with caller identity, source IP, and request parameters — strictly more useful than S3 access logs for security investigation. **Remediation prerequisite:** confirm CloudTrail data events are enabled at the org (CloudTrail trail with `data_resource = "AWS::S3::Object"` or equivalent management trail). |
| CKV_AWS_144 | `aws_s3_bucket.observability`, `aws_s3_bucket.application_data`, `aws_s3_bucket.ai_data` | Same as 01-bootstrap rationale — single-region landing zone by design. Each workload account is provisioned in one AWS region; CRR would double storage cost and add second-region IAM/KMS surface for marginal DR value. State, observability data, and application data are reproducible from primary sources (logs/metrics from the running cluster, application data from RDS PITR + EBS snapshots) under a region-loss recovery scenario. **Re-evaluate if multi-region becomes a requirement.** |
| CKV2_AWS_5 | `aws_security_group.grafana` | Conditionally created (`count = var.enable_managed_grafana ? 1 : 0`); attached to the AWS Managed Grafana workspace (`aws_grafana_workspace.main[0]`) via `vpc_configuration.security_group_ids` when active. Same false-positive pattern as 03-infrastructure conditional SGs. |
| CKV2_AWS_8 | `aws_rds_cluster.postgres` | Aurora cluster uses the managed RDS automated snapshot system (`backup_retention_period`, `preferred_backup_window`) plus `final_snapshot_identifier` on destroy. AWS Backup overlay would duplicate snapshots into a separate Backup Vault — useful for cross-account/cross-region backup centralization, but the landing zone is single-account and (per CKV_AWS_144 rationale) single-region. AWS Backup adds a second IAM/KMS surface and ~2× storage cost for snapshots that already exist in the RDS snapshot store. **Re-evaluate** when org centralizes backups via AWS Organizations + AWS Backup vaults. |
| CKV2_AWS_27 | `aws_rds_cluster.postgres` | Postgres query logging (`log_statement = all` or `pgaudit`) generates substantial CloudWatch Logs volume (approx. 1 line per statement × hundreds of QPS) at meaningful cost. Audit needs are met by CloudTrail RDS data events (cluster-level admin actions) + Performance Insights (slow queries, top queries by latency/wait). Statement-level logging is appropriate for compliance audits (PCI-DSS, HIPAA) but not as a default. **Remediation:** if compliance scope requires statement logging, set the cluster's `enabled_cloudwatch_logs_exports` to include `postgresql` and configure `pgaudit` parameters. |
| CKV2_AWS_57 | All `aws_secretsmanager_secret.*` (every one in `iam-s3-access.tf`, `observability-storage.tf`, `secrets.tf`) | Most secrets in this layer store **immutable infrastructure facts or externally-rotated credentials**, which the Secrets Manager rotation lambda model can't safely rotate: (a) infrastructure facts (psql host/port, redis host/port, S3 bucket names/ARNs/endpoints/region, observability bucket) are derived from terraform-managed AWS resources and only change on terraform apply; (b) externally-rotated credentials (zitadel master key, encryption keys, S3 access keys, registry credentials, Slack webhook URL, Google Search API key, ArgoCD GitHub App, RabbitMQ password, LiteLLM master/salt keys, RDS CA bundle, Grafana admin password, Azure OpenAI endpoint definitions, the credential-store token the deploy pipeline reads the others with) are rotated by their issuing systems (Zitadel, GitHub App, Bitnami operator, etc.) on schedules outside Secrets Manager's awareness. A rotation lambda would either (a) overwrite externally-managed secrets with regenerated values that immediately fail upstream verification, or (b) require a custom rotation handler per secret type — significant complexity for marginal value. **Compensating controls:** all secrets are KMS-encrypted, recovery-window-protected, and read in-cluster over EKS Pod Identity by one role scoped to this installation's `product:Environment` tag. `ci-credential-store` is the exception: the deploy pipeline reads it over branch-scoped OIDC, and that in-cluster role is explicitly denied it, because it opens the vault the other external values come from. **Re-evaluate per secret** if/when an upstream system supports SM-driven rotation. |
| CKV2_AWS_62 | `aws_s3_bucket.observability`, `aws_s3_bucket.application_data`, `aws_s3_bucket.ai_data` | Buckets are storage destinations for batch and stream writes from in-cluster workloads (Loki/Tempo for observability, ingestion pipelines for application/AI data). No Lambda, SQS, SNS, or EventBridge rule consumes object-create events from these buckets — adding S3 Event Notifications would emit events with no subscriber, producing CloudWatch noise without observable signal. If a future workflow needs reactive processing on object writes, configure Event Notifications + a target at that point. |

### 05-compute

#### Trivy

| Rule | Severity | Resource | Rationale |
|---|---|---|---|
| AVD-AWS-0104 | CRITICAL | `aws_vpc_security_group_egress_rule.eks_nodes_to_internet` | Workloads call third-party HTTPS APIs that have no AWS VPC endpoint — Azure OpenAI, Google Search, Slack webhooks — and that traffic leaves through the node ENI, so 443 to `0.0.0.0/0` via NAT is required. Container registry pulls do **not** depend on it: ECR interface endpoints plus the pull-through cache cover those. **Compensating controls:** port 443 only, egress-only via NAT (no inbound), private subnets. **Remediation:** route third-party API egress through an explicit proxy and scope this rule to prefix lists. |

`AWS-0040` and `AWS-0041` were removed: sbx sets only `eks_endpoint_private_access = true`,
so neither rule fires, and as unscoped file-level ignores they would have masked a genuine
public-endpoint regression.

#### Checkov

| Rule | Resource | Rationale |
|---|---|---|
| CKV_AWS_163 | `aws_ecr_repository.main` | `scan_on_push` is variable-driven per repo; registry-level enhanced scanning (`CONTINUOUS_SCAN` with `*` filter) provides strictly superior coverage — re-evaluates images when new CVEs are published |
| CKV_AWS_51 | `aws_ecr_repository.main` | `image_tag_mutability` is variable-driven per repo to support CI/CD patterns using mutable tags (e.g., `latest`, branch tags). Production repos should use `IMMUTABLE` tags; enforced via SCP (see below) |
| CKV_AWS_111 | `speech`, `aws_lb_controller` | `speech`: Transcribe streaming actions (`StartStreamTranscription`, `StartTranscriptionJob`) do not support resource-level constraints (AWS API limitation). `aws_lb_controller`: dynamically manages ELB/EC2 resources whose ARNs cannot be predetermined; tag-based conditions recommended for production hardening (see [official policy](https://github.com/kubernetes-sigs/aws-load-balancer-controller/blob/main/docs/install/iam_policy.json)) |
| CKV_AWS_290 | `speech`, `aws_lb_controller` | Same rationale as CKV_AWS_111 — write actions that either lack resource-level support (Transcribe) or require dynamic resource creation (LB controller) |
| CKV_AWS_355 | `cert_manager_route53`, `speech`, `aws_lb_controller` | `cert_manager_route53`: `ListHostedZones` and `ListHostedZonesByName` do not support resource-level constraints (AWS API limitation). `speech` and `aws_lb_controller`: same rationale as CKV_AWS_111 |
| CKV_AWS_356 | `cert_manager_route53`, `speech`, `aws_lb_controller` | Same resources as CKV_AWS_355 — checkov flags `*` for actions it considers restrictable, but these are either genuinely unscopable (Route53 List, Transcribe streaming) or dynamically managed (LB controller) |
| CKV_AWS_341 | `aws_launch_template.eks_nodes` | IMDS hop limit set to 2 — required for EKS. Pods access the instance metadata service through the node's network namespace, adding one network hop. AWS recommends `http_put_response_hop_limit = 2` for containerized workloads. IMDSv2 (`http_tokens = required`) is enforced. |
| CKV_AWS_24, CKV_AWS_25, CKV_AWS_260 | `aws_vpc_security_group_ingress_rule.eks_nodes_self` | Checkov false positive — rule uses `referenced_security_group_id` (self-referencing, node-to-node only), not `0.0.0.0/0`. Checkov's `AbsSecurityGroupUnrestrictedIngress` does not recognize `referenced_security_group_id` on `aws_vpc_security_group_ingress_rule` resources ([checkov#6624](https://github.com/bridgecrewio/checkov/issues/6624)). |
| CKV2_AWS_57 | `aws_secretsmanager_secret.acr_credentials`, `aws_secretsmanager_secret.dockerhub_credentials` | The secrets store upstream registry credentials used by ECR pull-through cache. The credentials are issued and rotated by **Azure** (the upstream registry), not by AWS Secrets Manager. A rotation lambda would either (a) overwrite the secret with regenerated values that fail Azure auth, or (b) require a custom handler that authenticates to Azure to issue a new token — significant complexity for a low-volume secret that's bound to the upstream registry's own rotation cadence. The seed-secrets.sh script populates the value from 1Password, mirroring Azure's rotation. **Compensating controls:** KMS-encrypted, IRSA-scoped IAM read access from EKS only. |
| CKV_AWS_109, CKV_AWS_111, CKV_AWS_356 | `aws_iam_policy_document.podvm_import` | VM Import/Export needs `ec2:RegisterImage`, `CopySnapshot` and `ModifySnapshotAttribute` on `*`: each creates the resource it names, so there is no ARN to scope to at call time. S3 and KMS access in the same policy **is** scoped, to the staging bucket and the general key. **Compensating controls:** the role trusts only `vmie.amazonaws.com` with the required `sts:ExternalId` **and** an `aws:SourceAccount` condition, and it exists only while `enable_podvm_image_import` is set. |
| CKV_AWS_18, CKV_AWS_144, CKV2_AWS_62 | `aws_s3_bucket.podvm_import` | Access logging, cross-region replication and event notifications on a staging bucket that holds one disk image for the minutes an import takes, then expires it after 7 days. Same rationale as the other buckets in this table. **Compensating controls:** KMS-encrypted, versioned, public access blocked, and created only while `enable_podvm_image_import` is set. |
| CKV_AWS_21, CKV_AWS_145, CKV2_AWS_6, CKV2_AWS_61 | `aws_s3_bucket.podvm_import` | Versioning, KMS encryption, the public access block and a lifecycle rule are all configured, each as its own `count`-gated resource in `podvm-import.tf`. Checkov's graph check cannot link a `count`-indexed bucket to its `count`-indexed companions, so it reads all four as absent — the same false positive it produces for conditionally created security groups. The layer's unconditional buckets do not trip it. Verified by inspection. |
| CKV2_AWS_5 | `aws_security_group.peer_pods` | The group is attached by `cloud-api-adaptor` at pod-VM launch (`AWS_SG_IDS` in the peer-pods ConfigMap), not by a Terraform resource, so checkov's graph check sees no attachment. Pod VMs are created and destroyed per sandbox; Terraform owns the group, the adaptor owns the instances. |

### 06-applications

#### Helm Values

| Setting | Chart | Rationale |
|---|---|---|
| `global.security.allowInsecureImages: true` | `rabbitmq-operator` | Bitnami legacy images (`bitnamilegacy/rabbitmq-cluster-operator`, `bitnamilegacy/rmq-messaging-topology-operator`) are not signed. Cosign signature verification fails for these images. **Remediation: migrate to signed Bitnami images or a private registry with enforced signing before production.** |

## Image registry origin

Container-image delivery requires every image a buyer pulls to resolve from one
registry. The nightly scan renders the blueprint, and
[`scripts/check-image-registry.py`](../scripts/check-image-registry.py) fails the
run when a rendered image comes from anywhere else and is not recorded in
[`scripts/image-registry-exceptions.json`](../scripts/image-registry-exceptions.json).

That file is a list of gaps, not approvals. An entry means the reference came
out of a render pointing somewhere other than the configured registry: a
third-party chart that sets its own image and is not routed through the mirror
— Elastic, Dex, KEDA, Reloader, Zitadel, External Secrets, the AWS Load
Balancer Controller, memcached, and the Kata and peer-pods stack. Each entry
names the component that pulls it. Removing one means the image is pulled
through the configured registry instead; adding one is a regression and needs
a reason.

Some entries appear in a render of `main` but not of a deploy branch. That is
not noise and not a fix: `main` holds the registry as a placeholder, and the
deploy branch holds it substituted and the images digest-pinned, so the two
branches do not describe the same references. Where an overlay on `main` names
a raw repository with no placeholder at all, the deploy branch is the only
place that image is routed, and an advance would carry the raw value over it.

The count is deliberately not repeated here — the nightly run reports it, and a
number in prose would be a snapshot that quietly goes stale. Read the file.

The list is the union across `main` and the deploy branches, because one file
serves every render. An entry a given render does not pull is reported, not
failed: a branch that has not taken a chart yet has not fixed anything. Run the
check with `--strict` against a complete render to find entries that genuinely
can go.

Two entries carry a floating tag rather than a version, so what they resolve to
can change with no change here: `quay.io/kata-containers/kubectl` and
`registry.suse.com/bci/bci-base`.

## What the vulnerability scan covers

Everything the nightly scan finds is reported. Three things fail it, and the
first runs before any finding is looked at: an entry in
[`.trivy-acceptances.yaml`](../.trivy-acceptances.yaml) **past its expiry date**
fails the scan on its own, so an acceptance cannot lapse quietly into a
permanent one. A run that fails with no findings reported is this.

A **vulnerability** fails the scan when it is HIGH or CRITICAL, sits in an OS
package, has a fixed version, and is not covered by an applicable entry in
[`.trivy-acceptances.yaml`](../.trivy-acceptances.yaml). An acceptance may name
an `images` list, and then applies only to those. Each entry is matched as a
substring rather than a whole name, so `mirror/grafana/` covers every image
beneath it — convenient for a base-image finding, and wider than it looks. The
same CVE can be accepted for one image and still fail the scan for another.

An entry carries five fields:

```yaml
  - id: CVE-2025-00000
    images: ["mirror/grafana/"]   # substring match; omit to accept everywhere
    expires: 2026-12-31           # YYYY-MM-DD, UTC
    owner: platform engineering
    statement: why this is carried, and what would close it
```

The expiry is not optional. CA 9.3 allows a finding to stand under "an
acceptance with an expiry date and an exception record", and this file is that
record — an entry past its date fails the scan rather than lapsing quietly, so
an acceptance cannot become permanent by being forgotten.

A **secret** fails the scan when it is HIGH or CRITICAL, whatever else is true
of it. Acceptances do not cover secrets at all: a secret in an image has to
leave the image and be rotated, so there is nothing to carry.

The narrowing is deliberate. An OS package has a newer image to move to; a
vulnerability compiled into a vendor's Go binary has nowhere to go until that
vendor rebuilds, and gating on it would leave a check that is red whatever
anyone does. Those findings are counted and reported rather than gated, which
is the same reasoning as an acceptance with an expiry: a permanently red check
teaches people to stop reading it.

Two things are therefore absent from the scan rather than clean in it.

**Sources that do not resolve.** The inventory renders the blueprint, so a
source it cannot render contributes no images. That is reported as a warning
and does not fail the run, because the list is known to be partial by design:
the private chart registries — `ghcr.io/unique-ag/helm-charts`,
`uniquecr.azurecr.io/helm` and the mirrored RabbitMQ operator chart — need
credentials the scan does not hold, and a chart that fails to render for any
other reason drops out the same way. The run names each one; read that list
before treating a green scan as whole-estate coverage.

**Images an operator builds at runtime.** The inventory is the render plus every
image entry in [`mirror-artifacts.yaml`](../06-applications/mirror-artifacts.yaml),
which is read directly because a hand-copied artefact has no chart to render. An
image in neither is not scanned. The ECK operator image is scanned through the
render, but the Elasticsearch cluster it creates is declared as a `version:`
inside a custom resource, so nothing names that image and it is absent from
both. Any component that works this way is outside the scan by construction,
not by exception.

## Pipeline role action set

`01-bootstrap/terraform/iam-pipeline-actions.tf` is generated by
`scripts/derive-pipeline-actions.py`. The set is the union of four sources,
because each alone is unsafe:

1. **What the role actually called**, from CloudTrail
   (`scripts/pipeline-observed-actions.json`). This covers the build path well
   but saw almost no teardown, because no full destroy ran in the window — so
   narrowing to observed traffic alone would pass every apply and fail partway
   through a destroy.
2. **The teardown counterpart of every create-ish action**, matched on the
   resource noun so irregular names are reached: `DeleteVpcEndpoints` is plural,
   `DeleteAlarms` is plural, KMS has `ScheduleKeyDeletion` and no `DeleteKey`
   at all, and a setting that is restored rather than deleted is reset
   (`ResetEbsDefaultKmsKeyId`).
3. **Every action the previous wildcard policy named explicitly**
   (`scripts/pipeline-retained-actions.json`). Those were deliberate, so
   narrowing may collapse a wildcard but never drops a named action. An action
   kept only by this rule is therefore not evidence that it is needed.
4. **The tag actions of every service the pipeline creates something in.**
   CloudTrail records none of these: tagging is an authorization check on the
   create or update call, not a call of its own, so observed traffic is blind to
   the whole class. AWS spells it four ways (`TagResource`, `CreateTags`,
   `AddTags`, `AddTagsToResource`) and each is taken with its removal
   counterpart, so a grant never lets the pipeline add a tag it cannot then
   remove. The rule is gated on the service having a create action: for one the
   pipeline only reads from, such as the SSM parameter holding the management
   server's AMI, there is nothing to tag and nothing is granted.

Plus `iam:PassRole`, which is an authorization check rather than an API call and
so never appears in CloudTrail at all; and a handful of services declared in HCL
behind a feature flag, which the CloudTrail window likewise never saw.

Rules 2 and 4 both match on the resource noun, which cannot bridge a setting
or a scaling operation that AWS exposes as its own API, named after the thing
being changed rather than the thing that owns it: `CreateRepository` and
`PutImageTagMutability` share no noun, nor do `AuthorizeSecurityGroupIngress`
and `ModifySecurityGroupRules`, nor `CreateReplicationGroup` and
`IncreaseReplicaCount`. Those are named one at a time in the script's `EXTRA`
table, each with the change that provokes the call.

Every name is validated against the AWS service reference, which also supplies
the authoritative read/write split via `IsWrite`. Two deliberate departures from
it: `kms:Decrypt` is treated as a read, because a terraform refresh calls it to
read an encrypted resource, while `kms:GenerateDataKey` stays a write.

The first apply after this change needs one permission the role does not yet
hold. The generated policies are tagged, and creating a tagged policy needs
`iam:TagPolicy` as well as `iam:CreatePolicy`. The set being installed grants
it, but the role doing the installing is still the previous one, so the apply
that introduces the narrowing cannot tag the policies it is creating. Grant
`iam:TagPolicy` to the pipeline role once, out of band, scoped to the
`*-pipeline-*` policies; it is redundant as soon as the apply succeeds, because
the installed set carries it.

The read set is attached to both roles and the write set only to the role that
applies, so the plan role holds reads a plan does not strictly need:
`secretsmanager:GetSecretValue` it does need (refreshing
`aws_secretsmanager_secret_version` calls it), and the ECR layer reads serve the
mirror job. `s3:GetObject` is the weakest-justified: it was never observed, and
its only known use, reading state, is separately granted scoped to the state
buckets. It is **not** redundant, though — on `Resource: "*"` it permits reading
any object in the account, which the scoped grant does not.

The plan role is read-only in the sense that it is never attached the write set.
It is not read-only against the state buckets: the state-access policy it shares
with the apply role carries `s3:PutObject` and `s3:DeleteObject` there, because a
plan takes and releases the state lock.

## VPC endpoint policies

Every interface endpoint, in both `03-infrastructure` and `04-data-and-ai`, limits
callers to principals in that layer's account, or in the organization when
`vpc_endpoint_policy_org_id` is set. `scripts/check-endpoint-policies.py`
fails the build when an endpoint has no policy at all, or declares a null or empty one.
The check reads the Terraform rather than a plan, so it needs no credentials and no state,
and it fails if it parses no endpoints — a broken parser must not read as a clean tree.
`--selftest` runs it against cases the check has already been wrong about: a null or
empty value, a body running into the next resource, braces inside comments, and a
quoted comment marker inside an interpolation. Coverage of both layers is guarded by
the `SOURCES` list in the script rather than by a self-test case.

### Resource perimeter, and the ten endpoints that cannot have one

A principal-only policy says who may call the endpoint, not what they may reach
through it, so the whole service stays open to anyone inside the perimeter.
`local.interface_endpoint_policy_with_resources` adds `aws:ResourceOrgID` (or
`aws:ResourceAccount`) beside the principal condition. Ten of the twenty
interface endpoints use it, and `scripts/check-endpoint-policies.py` fails the
build when a new one does not.

Ten cannot, because a resource condition denies an ARN no organization owns, and
these legitimately reach AWS-owned ones. Each is named in the script with its
reason, and a name left there after its endpoint goes also fails the build:

| Endpoints | Why a resource condition would break them |
|---|---|
| `ecr_api`, `ecr_dkr` | EKS add-on images come from AWS-owned registry accounts, and the pull-through cache's upstream is `public.ecr.aws` |
| `bedrock`, `bedrock_runtime`, `bedrock_agentcore`, `bedrock_agentcore_gateway` | A foundation-model ARN is `arn:aws:bedrock:<region>::foundation-model/<id>` — the account field is empty, so no organization owns it |
| `ec2` | `RunInstances` names the AMI it launches. The management server and the nodes boot Amazon-owned images (`data.aws_ami.amazon_linux_2023`, `owners = ["amazon"]`), and several EC2 actions do not support the ownership keys at all |
| `ssm`, `ssm_messages`, `ec2_messages` | Session Manager runs AWS-owned documents; `AWS-StartPortForwardingSessionToRemoteHost` is how this estate reaches the cluster at all |

The S3 gateway endpoint is outside the rule: it carries a tailored policy naming
the buckets it serves, and in-region S3 is where AL2023 repositories and
container layers live — see the in-region S3 endpoint note.

### STS is the one exception, deliberately

The STS endpoint uses `local.sts_endpoint_policy`, which adds a second statement for
`sts:AssumeRoleWithSAML` and `sts:AssumeRoleWithWebIdentity`.

A federated call reaches the endpoint before any role is assumed, so there is no
principal in the request context and `aws:PrincipalOrgID` is simply absent. A
`StringEquals` on an absent key is false, the Allow does not match, and the call is
denied — which would break every IRSA credential fetch in the VPC, including the
`uq-dogfood-sbx-use1-peer-pods` role that Conduct sandboxes use. Private DNS is
enabled on that endpoint, so all in-VPC STS traffic goes through it; there is no path
around the policy.

The second statement therefore scopes those two actions by the role they target
(`aws:ResourceOrgID`, or `aws:ResourceAccount` when no organization id is set) rather
than by the caller. This is the form AWS documents in
[Control access to AWS STS with VPC endpoint policies](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sts_vpc_endpoint_policies.html).
The role's own trust policy remains the control over which identities may assume it.

Finding a resource's body no longer needs a tokenizer. Four successive attempts to scan
strings and comments by hand each failed on a case the next one found, so the body now
ends at the first top-level closing brace — `terraform fmt` puts it at column 0 and the
validate job enforces the formatting. A trailing comment on that brace survives `fmt`,
so the pattern allows one. The remaining assumption is that no heredoc in these files
begins a line with `}`.

The S3 gateway endpoint is scoped by **resource** instead, and deliberately carries no
principal condition. Two of its statements name buckets AWS owns — the ECR layer store
and the Amazon Linux package repositories — and those requests do not necessarily carry
a principal from this account or organization. Adding a principal condition there would
risk denying image pulls and operating-system package installs on a private node, which
is how node bootstrapping breaks. Naming the exact buckets is the tighter control in any
case: it restricts what can be reached, not merely who may ask.


## Sandbox Environment Relaxations

The following settings are overridden in sbx `00-config.auto.tfvars` to enable fast iteration, teardown, and development access. These relaxations **must not** be applied to production workload accounts.

### 01-bootstrap

| Setting | sbx Value | Production Default | Risk |
|---|---|---|---|
| `kms_deletion_window` | `0` (immediate) | `30` days | KMS keys deleted without recovery window |
| `cloudwatch_log_retention_days` | `7` days | `30` days | Reduced audit trail |

### 03-infrastructure

| Setting | sbx Value | Production Default | Risk |
|---|---|---|---|
| `kms_deletion_window` | `0` (immediate) | `30` days | KMS keys deleted without recovery window |
| `cloudwatch_log_retention_days` | `7` days | `30` days | Reduced audit trail |
| `availability_zone_count` | `2` | `3` | Reduced availability |
| `single_nat_gateway` | `true` | `false` | Single point of failure for egress |
| `management_server_monitoring` | `false` | `true` | No detailed CloudWatch monitoring on bastion |

### 04-data-and-ai

| Setting | sbx Value | Production Default | Risk |
|---|---|---|---|
| `secrets_recovery_window_days` | `0` (immediate) | `30` days | Secrets deleted without recovery window |
| `aurora_deletion_protection` | `false` | `true` | Database can be accidentally deleted |
| `aurora_skip_final_snapshot` | `true` | `false` | No final snapshot on deletion — data loss |
| `aurora_instance_count` | `1` | `2` | No read replica, reduced availability |
| `elasticache_automatic_failover_enabled` | `false` | `true` | No automatic failover on failure |
| `elasticache_multi_az_enabled` | `false` | `true` | Single-AZ cache, no redundancy |
| `elasticache_snapshot_retention_limit` | `1` day | `5` days | Reduced backup retention |

### 05-compute

| Setting | sbx Value | Production Default | Risk |
|---|---|---|---|
| `alb_deletion_protection` | `false` | `true` | A load balancer can be deleted by accident |

The EKS public-endpoint relaxations that used to be listed here are gone: sbx now sets
`eks_endpoint_private_access = true` with no public override, and access is via SSM to the
management server.

## Production Guardrails via SCP

The sbx relaxations above should be enforced at the AWS Organizations level using Service Control Policies (SCPs). SCPs act as a preventive guardrail — even if Terraform configuration is misconfigured, the AWS API will deny the action in production accounts.

### Recommended SCPs

| SCP | Layers Affected | AWS Actions to Deny | Condition |
|---|---|---|---|
| Enforce KMS minimum deletion window | 01-bootstrap, 03-infrastructure | `kms:ScheduleKeyDeletion` | `kms:PendingWindowInDays` < 7 |
| Enforce Secrets Manager recovery window | 04-data-and-ai | `secretsmanager:DeleteSecret` | `secretsmanager:RecoveryWindowInDays` < 7 |
| Deny RDS deletion without protection | 04-data-and-ai | `rds:DeleteDBCluster` | When `deletion_protection` is `false` |
| Enforce RDS final snapshot | 04-data-and-ai | `rds:DeleteDBCluster` | When `SkipFinalSnapshot` is `true` |
| Deny public EKS endpoints | 05-compute | `eks:CreateCluster`, `eks:UpdateClusterConfig` | When `endpointPublicAccess` is `true` |
| Deny disabling ALB deletion protection | 05-compute | `elasticloadbalancing:ModifyLoadBalancerAttributes` | When `deletion_protection.enabled` is `false` |
| Deny public ELB creation | 05-compute | `elasticloadbalancing:CreateLoadBalancer` | When `scheme` is `internet-facing` (unless tagged `AllowPublic=true`) |
| Enforce EBS encryption by default | 05-compute | `ec2:DisableEbsEncryptionByDefault` | Unconditional deny |
| Enforce ECR immutable tags | 05-compute | `ecr:PutImageTagMutability` | When `imageTagMutability` is `MUTABLE` |
| Enforce CloudWatch monitoring | 03-infrastructure | `ec2:RunInstances` | When `monitoring.enabled` is `false` |

### Enforcement Strategy

SCPs are applied at the Organizational Unit (OU) level in AWS Organizations:

```
Root
  +-- Production OU          <-- All SCPs above attached here
  |     +-- prod accounts
  |     +-- stag accounts
  +-- Non-Production OU
  |     +-- dev accounts      <-- Subset of SCPs (KMS, Secrets Manager, RDS protection)
  +-- Sandbox OU              <-- No restrictive SCPs (fast iteration)
        +-- sbx accounts
```

This ensures the Terraform code remains environment-agnostic (variable-driven defaults are secure) while the organization boundary prevents accidental or intentional relaxation in production.

### Implementation Priority

1. **P0 (immediate)**: KMS deletion window, RDS deletion protection, RDS final snapshot, Secrets Manager recovery window — prevent irreversible data loss
2. **P1 (before prod)**: Public EKS endpoint, EBS encryption, ALB deletion protection — prevent exposure and accidental deletion
3. **P2 (hardening)**: ECR immutable tags, public ELB creation, CloudWatch monitoring — defense in depth
