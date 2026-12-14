# 05-compute Layer

## Overview

The compute layer provides containerized compute infrastructure: Amazon EKS with Pod Identity-based workload IAM and Amazon ECR with pull-through caching (Docker Hub, ECR Public, Quay, GHCR, ACR). This layer supports three network distribution models (see [root README](../README.md#network-access-model)):

- **Internal** (default): Private-only access via corporate network (VPN / Direct Connect / Transit Gateway)
- **CloudFront**: Public internet access via CloudFront edge network — NLB, ALB, and VPC Origin are managed in the infrastructure layer (`enable_ingress_nlb`, `enable_cloudfront_vpc_origin`)
- **Dual**: Both corporate network and public internet access (Transit Gateway configured in infrastructure layer)

ACR credentials use Terraform's `secret_string_wo` write-only attribute and `ephemeral` variables so they never appear in state or plan files.

## Design Rationale

### EKS Architecture

The EKS cluster is configured for **private-only API access** with IAM-based authentication:

- **Authentication Mode**: `API` only — access entries replace the legacy `aws-auth` ConfigMap
- **Access Entries**: Management server (cluster admin) + SandboxAdministrator (sbx only)
- **KMS Encryption**: Cluster secrets encrypted with the customer-managed general KMS key from infrastructure layer
- **Control Plane Logging**: All 5 log types (`api`, `audit`, `authenticator`, `controllerManager`, `scheduler`) to CloudWatch
- **Private Endpoints**: API server accessible only from within the VPC; public access disabled
- **Security Groups**: Cluster SG allows 443 from VPC endpoints SG, nodes SG, and management server SG; egress restricted to VPC CIDR. Nodes SG uses standalone `aws_vpc_security_group_*_rule` resources (self, VPC CIDR ingress; HTTPS egress to VPC), attached to nodes via launch template. If ingress NLB exists, the EKS managed cluster SG also allows inbound from NLB SG for health checks.

### Zonal Shift

`zonal_shift_config` registers the cluster with Amazon Application Recovery
Controller. Nothing moves until someone starts a shift; what the registration buys is
the lever. With a shift active against the cluster ARN, ARC cordons the nodes in the
named zone, the EndpointSlice controller drops that zone's pod endpoints from
east-west traffic, and managed node groups stop launching there. Pods are not
evicted, so capacity returns when the shift is cancelled — with one caveat below.

Three things have to line up, and the IAM grant is only one of them. Karpenter holds
`arc-zonal-shift:GetManagedResource` conditioned on this cluster's ARN, but it acts on
a shift only when `settings.enableZonalShift` is set — the chart default is `false`,
so the Karpenter overlay sets it explicitly. Fargate is not covered at all: EKS
Fargate does not participate in zonal shift, and the sandbox profile's pods simply
prefer other zones when Fargate itself notices a zonal event.

Three behaviours are worth knowing before anyone pulls the lever:

- **The endpoint fail-safe.** If a workload has *all* of its endpoints in the shifted
  zone, EKS keeps sending traffic to them rather than leaving the service with none.
  So the single-replica stores below keep serving through a shift — they do not go
  dark.
- **No recovery path for a zonal volume.** The nodes in the shifted zone are cordoned,
  so a pod that restarts during a shift has to land elsewhere, and an EBS volume
  cannot follow it across a zone boundary. A store that was serving happily stays down
  until the shift is cancelled.
- **A cancelled shift can linger in Karpenter.** Karpenter rebuilds its shift cache
  from the API, but replaces it wholesale only when the API returns *no* shifts;
  otherwise it merges what came back over the old map and never drops an entry that
  has gone. Cancelling a shift and leaving it cancelled is therefore safe — the next
  refresh sees an empty response and clears the cache. Moving a shift is not: cancel
  the shift on one zone and start one on the other before that refresh lands, and the
  response holds only the new zone, so the old entry survives until the moment its
  original expiry would have passed. Karpenter then treats **both** zones as shifted
  and will provision in neither, which on a two-zone cluster is all of it. A cancelled
  zone can also reappear on its own around controller startup, where concurrent
  refreshes race and a response sent before the cancel can land after it.

  Do not treat elapsed time as proof the cache is clear: the line that reports a
  refresh is logged at debug, and Karpenter runs at the chart's default level here,
  so there is nothing to read. **Restarting the Karpenter controller is the remedy** —
  it starts with an empty map and hydrates from current state, so only genuinely
  active shifts survive. Until that first read succeeds the map is empty and every
  zone reads as unshifted, so check the controller logged no
  `failed to hydrate zonal shift cache`; that one is an error and does show at the
  default level. Otherwise the entry clears at its original expiry. Verified
  against `pkg/providers/arczonalshift/arczonalshift.go` in karpenter-provider-aws;
  ARC itself forbids two active customer-initiated shifts on one resource.

**Autoshift is deliberately not enabled.** Autoshift hands AWS the trigger and adds
practice runs that evacuate a *healthy* zone on a schedule, and AWS asks you to
confirm first that the cluster can run with one zone fewer. This installation cannot,
for two reasons that are structural rather than configuration:

- It spans two zones, so losing one halves compute rather than removing a third, and
  new nodes cannot be launched in the shifted zone to make up the difference.
- Every stateful store runs a single replica on a zonal EBS volume, and the volumes
  are split across both zones — the metrics and queue stores in one, the search,
  vector and trace stores in the other. The fail-safe keeps them reachable, but any
  restart during a practice run is unrecoverable until the run ends, and a weekly
  window in which half the stores cannot be rescheduled is not a drill worth having.
  The single-replica reasons are recorded per workload in
  `06-applications/scheduling-exceptions.yaml`.

Autoshift becomes reasonable once those stores are replicated across zones (the
`closes_when` conditions in that file) and the product workloads carry zone topology
spread constraints. Until then the manual lever is the right level of support — but
it is a lever, not a reflex: a shift pushes the shifted zone's traffic onto the
remaining replicas and stops the cluster scaling into the zone it left, so confirm
the remaining zone can carry the load before starting one.

### Node Groups

Node groups are defined via the `eks_node_groups` variable (a map of pool configurations). All pools share the same IAM role and deploy across all private subnets (multi-AZ):

- Each pool supports configurable instance types, capacity type (ON_DEMAND/SPOT), disk size, scaling limits, labels, and taints
- Pool names become the node group suffix: `{naming-id}-{pool-name}`
- Node IAM role includes `AmazonEKSWorkerNodePolicy` and `AmazonEC2ContainerRegistryReadOnly`
  (`AmazonEKS_CNI_Policy` sits on a separate role reached by Pod Identity, not here), plus an inline policy for `ecr:BatchImportUpstreamImage` and `ecr:CreateRepository` (pull-through cache)

### EKS Addons

Five managed addons, all deployed after the node group is ready:

| Addon | Purpose |
|---|---|
| `eks-pod-identity-agent` | Required for Pod Identity associations |
| `aws-ebs-csi-driver` | PersistentVolumeClaim provisioning (gp3); Pod Identity via standalone association |
| `coredns` | Cluster DNS |
| `kube-proxy` | Network proxy |
| `vpc-cni` | VPC-native pod networking |

> **Note**: The EBS CSI addon uses `lifecycle { ignore_changes = [service_account_role_arn] }` because cross-account assumed roles cannot call `UpdateAddon` with role changes (PassRole restriction). The Pod Identity association is managed separately.

### Pod Identity Roles

18 IAM roles use the `pods.eks.amazonaws.com` service principal with `sts:AssumeRole` + `sts:TagSession` (EKS Pod Identity pattern, not legacy IRSA):

| Role | Namespace | Service Account | AWS Permissions |
|---|---|---|---|
| EBS CSI Driver | `kube-system` | `ebs-csi-controller-sa` | `AmazonEBSCSIDriverPolicy` (managed) + KMS encrypt/decrypt for EBS encryption |
| EFS CSI Driver | `kube-system` | `efs-csi-controller-sa` | `AmazonEFSCSIDriverPolicy` (managed) |
| VPC CNI | `kube-system` | `aws-node` | `AmazonEKS_CNI_Policy` (managed), moved off the node role so a pod cannot borrow it |
| Cluster Secrets | `unique` | `external-secrets` | Secrets Manager `GetSecretValue`/`DescribeSecret` + KMS `Decrypt` |
| Cert-Manager Route 53 | `unique` | `cert-manager` | Route 53 `ChangeResourceRecordSets`, `GetChange`, `ListHostedZones` |
| Assistants Core | `unique` | `assistants-core` | Bedrock `InvokeModel`/`InvokeModelWithResponseStream` + S3 CRUD on `*-ai-data` + Secrets Manager `GetSecretValue` + AgentCore `InvokeWebSearch` (and `InvokeGateway` when the gateway is enabled) |
| LiteLLM | `unique` | `litellm` | Bedrock `InvokeModel`/`InvokeModelWithResponseStream` |
| Chat | `unique` | `backend-service-chat` | S3 CRUD on `s3-*-application-data-*` and `s3-*-ai-data-*` including object versions + KMS `Encrypt`, `Decrypt`, `GenerateDataKey` |
| Ingestion | `unique` | `backend-service-ingestion` | S3 CRUD on `s3-*-application-data-*` and `s3-*-ai-data-*` including object versions + KMS `Encrypt`, `Decrypt`, `GenerateDataKey` |
| Ingestion Worker | `unique` | `backend-service-ingestion-worker` | Bedrock `InvokeModel`/`InvokeModelWithResponseStream` + S3 CRUD on `s3-*-application-data-*` and `s3-*-ai-data-*` including object versions + KMS `Encrypt`, `Decrypt`, `GenerateDataKey` |
| Speech | `unique` | `backend-service-speech` | Transcribe `StartStreamTranscription`, `StartTranscriptionJob`, etc. |
| AWS LB Controller | `unique` | `aws-load-balancer-controller` | EC2, ELBv2, IAM, Cognito, ACM, WAFv2, Shield (manages TargetGroupBindings) |
| Prometheus | `unique` | `kube-prometheus-stack-prometheus` | Managed Prometheus `RemoteWrite`, `GetLabels`, `GetSeries`, `GetMetricMetadata` |
| Grafana | `unique` | `kube-prometheus-stack-grafana` | Managed Prometheus `QueryMetrics`, `GetLabels`, `GetSeries`, `GetMetricMetadata` + CloudWatch `GetMetricData`, `ListMetrics`, `GetMetricStatistics`, `DescribeAlarmsForMetric` + Logs `StartQuery`, `DescribeLogGroups`, `GetLogGroupFields` |
| Loki | `unique` | `loki` | S3 `ListBucket` + object CRUD on its chunk store + KMS `Encrypt`, `Decrypt`, `GenerateDataKey` |
| Tempo | `unique` | `tempo` | S3 `ListBucket` + object CRUD on its trace store + KMS `Encrypt`, `Decrypt`, `GenerateDataKey` |
| Peer Pods | `sbx` | `cloud-api-adaptor`, `peerpodctrl-controller-manager` | EC2 `RunInstances` on a `PeerPod`-tagged instance, `TerminateInstances` on the same tag, `CreateTags` on create only, plus the Describes the adaptor calls. Also grant and decrypt on the general KMS key — the pod VM AMI is encrypted, so EC2 creates a grant on the caller's behalf at launch |
| Karpenter | `kube-system` | `karpenter` | EC2 Describes, `pricing:GetProducts`, and AWS's published AMI parameters in SSM; `RunInstances`/`CreateFleet` only on resources tagged for this cluster, `TerminateInstances` on the same tag, `PassRole` limited to the Karpenter node role, and read on the interruption queue |

Bedrock roles grant access to foundation models (`arn:aws:bedrock:*::foundation-model/*`), and inference profiles in the deployment region: the system cross-region profiles (`inference-profile/*`, whose ARNs carry the account) and, for LiteLLM, the application profiles (`application-inference-profile/*`).

### Bedrock AgentCore

AgentCore Web Search is reached two ways, and the difference is which principal
holds the search permission:

| Path | Caller needs | Who calls web search |
|---|---|---|
| `InvokeWebSearch` API | `bedrock-agentcore:InvokeWebSearch` | the workload itself |
| AgentCore gateway (MCP) | `bedrock-agentcore:InvokeGateway` on the gateway | the gateway's service role |

The managed tool is owned by AWS, so its ARN carries the literal account `aws`
(`arn:aws:bedrock-agentcore:<region>:aws:tool/web-search.v1`), not this account's
id. Nothing is created for the API path; it is a grant only.

The gateway path is what makes governance possible: a target can carry domain
allow/deny lists the calling agent cannot read or override, because the agent
holds only `InvokeGateway` while the gateway's service role reaches web search.
Two defaults qualify that, and both have to be changed to rely on it:

- The target here sets `ParameterValues = {}`, so **no domain list is configured**.
  Set `parameterValues.domainFilter` on the target before treating it as a control.
- `enable_agentcore_web_search` is independent of the gateway and defaults to
  `true`, so the workload keeps the direct grant and can call web search without
  passing through the gateway. Gateway-only access means setting it to `false`.

The gateway is off by default (`enable_agentcore_gateway`) because it creates
billable resources, and uses `AWS_IAM` authorization so in-cluster callers
authenticate with their Pod Identity credentials.

With `enable_agentcore_endpoint` set, both paths reach the service over
PrivateLink rather than the internet — the API through `bedrock-agentcore`, the
gateway through `bedrock-agentcore.gateway`, a separate service. PrivateLink is a
private connection to an AWS service, not the service running inside the VPC;
with the endpoints disabled, calls take whatever egress the VPC has.

The gateway's connector target is created with `aws_cloudcontrolapi_resource`
rather than `aws_bedrockagentcore_gateway_target`, which supports every target
type except the `connector` this needs.

### Conduct Pod VM Image

Conduct sandboxes run as Kata peer pods: `cloud-api-adaptor` launches one EC2 instance per sandbox from a **pod VM AMI**, an image built by the Confidential Containers project rather than derived from the EKS worker AMI. It is not created by Terraform — the AMI ID is supplied as the `<PODVM_AMI_ID>` placeholder in `instance-config.yaml`, and `validate-instance.sh` fails until it is set.

Two ways to obtain one:

**Copy the upstream image (sbx only).** The project publishes a pod VM AMI per release in `us-east-2`. `./05-compute/scripts/copy-podvm-ami.sh <env>` copies it into this deployment's region, re-encrypted under the general KMS key, and tags both the image and its snapshot with where they came from.

What it checks before copying:

- Architecture, boot mode and TPM support on every source image — a mismatch means the wrong image, not a cosmetic difference.
- Name and owner **only for the pinned AMI**, which is the CAA version the `peerpods` chart vendors. Bumping the chart means re-pinning it. With `--source-ami` those two are unknown, so it warns instead and tags the result accordingly rather than claiming upstream provenance.
- That the caller's account matches the environment's, and that both layers' state is for the same environment — each is init'd separately, so they can disagree and silently mix one environment's region with another's key. Without readable state it cannot check either, so it requires `--region` and `--kms-key-arn` explicitly rather than guessing.

`--verify-only` runs the source checks alone, and needs no state and no environment.

Understand what that image is before relying on it:

- Upstream describes it as a **debug** image published for proofs of concept. That is a
  build variant, not a label: the project's `make image-debug` target adds debugging
  packages and **enables serial console access into the pod VM**, which is at odds with
  the VM's purpose here.
- It is published by an AWS account that appears nowhere in the project's repository or CI, and which has published exactly one public AMI. There is no cryptographic link between that account and the project.
- Its backing snapshot is unencrypted upstream; the copy re-encrypts it, which addresses encryption but not provenance.

This is acceptable for `sbx`, where the value is verifying that the peer-pods path works end to end. It is **not** an acceptable basis for the sandbox boundary anywhere the sandbox runs real untrusted work.

**Build it from source (the intended path).** Two scripts, split so the image source and the AWS half are independent:

```bash
# On a Linux host with Docker — mkosi needs a privileged container
./05-compute/scripts/build-podvm-image.sh --check    # confirm the host first
./05-compute/scripts/build-podvm-image.sh            # writes to $TMPDIR/podvm-build

# From anywhere with credentials for this account. Use deploy.sh, not a bare
# terraform apply: the layer needs both tfvars files, and neither is auto-loaded.
TF_VAR_enable_podvm_image_import=true ./scripts/deploy.sh compute sbx
# --skip-scan: trivy vm cannot read this image's squashfs root (see below).
./05-compute/scripts/import-podvm-ami.sh --image "$TMPDIR/podvm-build/podvm-v0.23.0-x86_64.raw" --skip-scan
./scripts/deploy.sh compute sbx
```

The build clones the CAA version pinned in the script — it must match the `peerpods` chart's appVersion — runs upstream's `make` unmodified, and writes a `.provenance` file recording the ref, commit, mkosi version and SHA256. The import refuses to proceed if the image no longer matches that record, and tags the AMI `Provenance=built-from-source` only when that check actually ran.

The build also sets `VERIFY_PROVENANCE=yes`. Upstream's Makefile defaults it to `no`, though their release workflow sets it — so this matches how the published binaries are built rather than improving on it. The Makefile then runs `gh attestation verify` against the kata-agent and guest-component binaries as it pulls them, asserting each was built on its own repository from the expected commit — so the binaries baked into the image are attested even though the published pod VM artifact is not. `--no-verify-provenance` opts out. It needs no extra host tooling — `gh` and `oras` are installed inside the build container.

`TEE_PLATFORM` is deliberately left at its default of `none`. That builds filesystem-attester support only, which is what `DISABLECVM: "true"` in the overlay asks for; `TEE_PLATFORM=snp` is for confidential pod VMs on SEV-SNP instance types. The build otherwise needs no unusual hardware — upstream runs it on a stock `ubuntu-24.04` runner. `TEE_PLATFORM=none` is passed on the make command line rather than left to the Makefile default, because an exported value would win over `?=` and build something the provenance record does not describe. The host needs git, make, `qemu-img`, `yq` 4.x and Docker with buildx; `gh`, `oras` and `jq` are installed inside the build containers.

**Import staging is off by default.** `enable_podvm_image_import` creates the bucket and role VM Import/Export needs, and nothing else uses them, so they should not stand between imports. The role is scoped to the staging bucket, the general KMS key, and the snapshot/image calls that cannot be resource-scoped because they create the resource they name. Contrast upstream's `raw-to-ami.sh`, which creates an account-wide `vmimport` role with `Resource: "*"` on `ec2:RegisterImage`, `CopySnapshot` and `ModifySnapshotAttribute`, an unencrypted bucket, and cleans up neither.

The registered AMI is UEFI with `TpmSupport=v2.0`, IMDSv2-only, and encrypted under the general KMS key. The import reads all five properties back and **fails**, naming every mismatch, rather than handing over an image that would boot and then fail to attest — a slow thing to diagnose. The AMI is already registered at that point, so the error says to deregister it before re-running. The same check runs when an AMI of that name already exists, since one left behind by a run that failed these checks is not evidence of a usable image.

Debug builds are kept separate end to end: the output file, the AMI name and the `Provenance` tag all carry the variant, so a debug image cannot occupy the release name or be mistaken for one.

**Assurance on the result.** The import runs `trivy vm ami:<id>` automatically (`--skip-scan` to opt out), and it only works on an image we own — trivy cannot read public snapshots, so the upstream AMI cannot be scanned in place at all.

**`trivy vm` cannot read a pod VM image.** The root filesystem is a squashfs partition under dm-verity. `trivy vm` reports `OS is not detected`, scans nothing and exits 0 — so the import now rejects an undetected OS rather than reporting a clean image it never read. `trivy vm` is EXPERIMENTAL, supports only VMDK for local files, and cannot read LVM layouts either.

`scripts/scan-podvm-raw.sh` now does exactly this, and the workflow runs it before registration with no way to skip it.

It fails closed: a missing scanner, trivy exiting above 1, a tree it could not read, and an empty result set are all failures, because this image becomes the root filesystem of every sandbox. An accepted finding needs an expiry date and an exception record, in a file passed with `--accept`, one `<ID> <YYYY-MM-DD> <record>` per line; an entry past its date stops applying.

Scan it this way instead, which does work: attach the image (a volume from its snapshot, or `losetup -P` on the raw), mount the squashfs root read-only and run `trivy rootfs` against the mount. That identifies the Ubuntu release and the Go binaries. Two limits to know: the image carries **no dpkg database**, so OS packages cannot be enumerated by any scanner and an `os-pkgs` count of zero means unknown rather than clean; and `kata-agent` is a Rust binary, outside trivy's Go analyzer.

**The SBOM, and what it cannot see.** `--sbom <path>` writes a CycloneDX inventory from the same mount the scan uses, so the component list and the findings describe one attachment of the image rather than two. The workflow writes it beside the build, uploads it as the `podvm-sbom` artifact, and attests it against the `.raw` with `actions/attest-sbom` — the provenance attestation says how the image was built, this one says what ended up in it.

Read its coverage with the two limits above in mind, because they bound the SBOM exactly as they bound the scan: with no dpkg database in the image, **no scanner can enumerate the OS packages**, so their absence from the document is a gap rather than a clean result; and `kata-agent` is a Rust binary, so its crates are outside trivy's analyzers. What the inventory does carry is the Ubuntu release and the Go modules compiled into the Go binaries. A zero-component result is reported as a warning rather than written out silently — the scan's own "no results means not looked at" check runs first, so by that point an empty inventory means nothing was enumerable, not that nothing was read.

**Importing upstream's non-debug artifact instead.** The project publishes the plain pod VM as an OCI artifact — `quay.io/confidential-containers/podvm-generic-ubuntu-amd64`, with the debug variant under a separate `-debug-` name. `import-podvm-ami.sh` accepts the qcow2 directly and converts it, naming the raw after the qcow2's digest so a leftover conversion of a different image cannot be reused. It avoids the serial console but not the provenance question: the build workflow runs `actions/attest` with `push-to-registry`, yet neither the registry's referrers nor GitHub's attestation API holds an attestation for the released digest.

### Fargate Sandbox Isolation

The alternative to peer pods: each Conduct sandbox pod runs in its own AWS-managed Firecracker microVM on EKS Fargate, with no node pool to operate. `var.fargate_profiles` turns it on; an empty map (the default) creates only the sandbox security group, unattached, so the layer-06 SecurityGroupPolicy always has an ID to reference. Only the sandbox pods belong there. `sbx-gateway` and the agent-sandbox controller share or serve the `sbx` namespace but stay on the EC2 node groups, so a profile must select by label, never by namespace alone (a validation enforces non-empty labels):

```hcl
fargate_profiles = {
  sandbox = {
    namespace = "sbx"
    labels    = { "unique.app/sandbox-template" = "unique-polyagent-001-fargate" }
  }
}
```

That label is set only by the Fargate sandbox template, overriding the chart default that every template shares. Then set `aws.sandbox.templateName` to `unique-polyagent-001-fargate` in `instance-config.yaml`.

Network controls differ from the EC2 node groups:

- **No Kubernetes NetworkPolicy.** The VPC CNI does not govern Fargate pods, so policies would be inert. The `fargate_sandbox` security group is the L4 control instead, attached per pod by the SecurityGroupPolicy in `06-applications/sbx/conduct-manifests/`. It allows egress to `sbx-gateway`, DNS, in-VPC HTTPS and the S3 gateway endpoint (ECR image layers), plus ingress from the sandbox router and the control plane (logs and exec).
- **`sbx-gateway` remains the L7 control** for all sandbox egress.

A ValidatingAdmissionPolicy in the same directory rejects a Fargate sandbox pod that no profile matched, instead of letting it run on an EC2 node.

### ECR

ECR provides **secure container image storage** with automated vulnerability scanning:

- **Repositories**: Per-application, KMS-encrypted, configurable tag mutability and lifecycle policies
- **Scanning**: Registry-level scanning is set by the landing zone, not by this layer; repositories keep their own `scan_on_push`
- **EventBridge**: Captures ECR image scan findings with CRITICAL or HIGH severity (rule created, SNS target commented out for future use)

### ECR Pull-Through Cache

Pull-through cache reduces external registry dependencies and egress costs. For authenticated registries (Docker Hub, GHCR), creating pull-through cache rules with credentials is the recommended approach — it avoids rate limits and provides reliable, cached access to upstream images.

- **Supported Upstream Registries**: Docker Hub, ECR Public, Quay.io, GCR, GHCR, Azure Container Registry (ACR). Enabled registries are configured via `ecr_pull_through_cache_upstream_registries`.
- **ACR Credentials**: Terraform creates the secret *container* only — `aws_secretsmanager_secret.acr_credentials`, named `ecr-pullthroughcache/<registry-url>` — and never the value, so the credentials never enter Terraform state or a plan file. The value is a JSON object with `username` and `accessToken`, written by `scripts/deploy-with-acr.sh` (which reads them from 1Password) or by the secret-seeding script. A resource policy grants the ECR service-linked role access to the secret. ECR reads the secret when it creates a pull-through rule, so on a fresh account the first apply creates the secret and then fails creating the `uniquecr` rules: write the credential and re-run the layer. The deploy workflow's seeding job runs after this layer whether or not it succeeded, so it can write the credential without a workstation. It probes only the secrets that are still empty, and stops before the first write if any one of those has no source it can read — so on a fresh account, where `acr-credentials` and `argocd-github-app` are both empty, a store that resolves only one leaves both unwritten. A secret that already holds a value is not probed, so a source that has since stopped resolving does not block the others unless `--force` or `--verify-sources` is given. The full sequence, and what it costs from an empty store, is in `06-applications/README.md` under Seeding from CI.
- **Docker Hub Credentials**: same shape, gated on `enable_dockerhub_pull_through`. Terraform creates `aws_secretsmanager_secret.dockerhub_credentials`, named `ecr-pullthroughcache/docker.io`, and the seeding script writes `username` and `accessToken`. Docker Hub refuses anonymous pull-through, so **seed the value before adding `docker.io` to `ecr_pull_through_cache_upstream_registries`** — the rule cannot be created against an empty secret.
- **Rotating ACR credentials**: re-run `./scripts/deploy-with-acr.sh compute <env>`, or write the value directly. Either way `put-secret-value` adds a new version against the same ARN, so the pull-through cache rules keep resolving and **no Terraform change is needed**.
- **ACR Alias**: Automatically extracted from `acr_registry_url` (e.g., `myregistry` from `myregistry.azurecr.io`), registered as both the full URL and the short alias
- **Conditional**: ACR-related cache rules are skipped entirely if `acr_registry_url` is empty
- **Must match exactly**: the ACR entries in `ecr_pull_through_cache_upstream_registries` (the full `<registry>.azurecr.io` hostname and its short alias) must equal `acr_registry_url` and the alias derived from it. Entries with no known upstream URL are dropped without error, so a mismatch shows up only as unpullable application images; the `check` block in `ecr.tf` raises a warning when this happens. `06-applications/scripts/configure-instance.sh` rewrites the registry list and the root `common.auto.tfvars` `acr_registry_url` together to keep them in step. `06-applications/secrets.yaml` needs no third rewrite: its `acr-credentials` entry spells the target `ecr-pullthroughcache/${acr_registry_url}` and the seeding script resolves it from the same root tfvars, so the inventory follows the registry wherever it is set, and skips the entry entirely when it is empty — matching the `count` on the secret above.

### Ingress NLB, ALB, and CloudFront VPC Origin (Infrastructure Layer)

The ingress NLB, ALB, and CloudFront VPC Origin are **managed in the infrastructure layer** (`03-infrastructure`), not in this layer. This separation keeps pure networking resources independent of EKS:

- **Ingress NLB**: Terraform-managed internal NLB with IP-type target groups. The AWS Load Balancer Controller (deployed in the applications layer) registers ingress controller pod IPs via `TargetGroupBinding` CRDs — no manual target registration or `kong_nlb_dns_name` variable needed.
- **CloudFront ALB**: Internal ALB for CloudFront VPC Origin, forwards to NLB
- **VPC Origin**: Shared with connectivity account via AWS RAM

Architecture: `CloudFront -> ALB -> Ingress NLB -> Ingress Controller pods (via TargetGroupBinding)`

This compute layer provides only the **AWS Load Balancer Controller IAM role** (Pod Identity), since it requires the EKS cluster name. See the infrastructure layer README for NLB/ALB/VPC Origin configuration.

### VPC Endpoint

- **EKS Interface Endpoint**: `com.amazonaws.{region}.eks` — enables `kubectl` and EKS API calls from private subnets without internet access. Uses the shared VPC endpoints security group from infrastructure layer.

## Resources

### EKS Cluster

- **Cluster**: Private endpoint, KMS-encrypted secrets, API-only auth mode, 5 control plane log types, registered with ARC for zonal shift (autoshift off)
- **Access Entries**: Management server (cluster admin) + SandboxAdministrator (sbx-only, cluster admin)
- **Security Groups**: Cluster SG (443 from VPC endpoints, nodes, management server; NLB if present) + Nodes SG (standalone rules: self, VPC CIDR, cluster) and the workload identity SG from 03 (`workload_security_group_id`), both attached via launch template
- **Launch Template**: Per node group — attaches the nodes SG and 03's workload identity SG, encrypted gp3 EBS (KMS), IMDSv2 enforced (hop limit 1)
- **CloudWatch Log Group**: `/aws/eks/eks-{naming-id}/cluster`, KMS-encrypted, configurable retention

### EKS Node Groups

- Configurable pool map via `eks_node_groups` — each pool creates `{naming-id}-{pool-name}`
- **IAM Role**: Shared role with 3 managed policies + 1 inline (ECR pull-through cache)

### EKS Addons

- `eks-pod-identity-agent`, `aws-ebs-csi-driver`, `coredns`, `kube-proxy`, `vpc-cni`
- All use `resolve_conflicts_on_update = "OVERWRITE"`, depend on node group

### ECR

- **Repositories**: KMS-encrypted, scan-on-push, configurable lifecycle policies
- **Registry Scanning**: Enhanced or Basic, continuous scanning on all repositories
- **EventBridge Rule**: Captures CRITICAL/HIGH scan findings

### ECR Pull-Through Cache

- **Cache Rules**: Configurable via `ecr_pull_through_cache_upstream_registries`; ACR rules are conditional on `acr_registry_url`
- **ACR Secret**: Secrets Manager with `secret_string_wo`, KMS-encrypted, resource policy for ECR service-linked role

### VPC Endpoint

- **EKS**: Interface endpoint, private subnets, private DNS enabled

## Security Principles

### Encryption

- **At Rest**: EKS secrets, ECR images, CloudWatch logs — all use customer-managed KMS keys from infrastructure layer
- **In Transit**: TLS for EKS API

### Network Isolation

- **EKS**: Private endpoint only, no public API access
- **Nodes**: Private subnets, standalone SG rules (self, VPC CIDR, cluster); the nodes SG and 03's workload identity SG are attached via launch template
- **VPC Endpoint**: Private access to EKS API without internet

### Access Control

- **EKS Auth**: API-only mode, access entries (no `aws-auth` ConfigMap)
- **Pod Identity**: 18 roles with least-privilege policies, `pods.eks.amazonaws.com` service principal
- **ACR Credentials**: Write-only (`secret_string_wo`) + ephemeral variables — never in Terraform state or plan files

### Audit and Compliance

- **Terraform Version**: Pinned to `>= 1.10.0` (native S3 locking)
- **AWS Provider**: Pinned to `~> 5.100`
- **Control Plane Logging**: All 5 EKS log types enabled
- **CloudWatch Retention**: Configurable per environment (default 7 days)

### Suppressed Security Findings and Production Guardrails

All scanner findings are either fixed or explicitly suppressed with rationale. Inline `#checkov:skip` comments and `.trivyignore.yaml` entries reference the central security baseline document. Sandbox relaxations and SCP enforcement recommendations are also documented there.

See **[docs/security-baseline.md](../docs/security-baseline.md)** for the complete suppression inventory, sbx relaxation matrix, and SCP implementation guide.

## Deployment

### Prerequisites

1. Infrastructure layer deployed (provides VPC, KMS keys, subnets, VPC endpoints, management server, ingress NLB, ALB, VPC Origin)
2. `common.auto.tfvars` configured at repository root
3. Environment-specific configuration in `environments/{env}/00-config.auto.tfvars`

### Configuration

Key configuration options (defaults shown, override per environment):

```hcl
# EKS
eks_cluster_version           = "1.28"       # override per env
eks_endpoint_private_access   = true
eks_endpoint_public_access    = false

# Node pools (map of pool configs — override per env)
eks_node_groups = {
  steady = {
    instance_types = ["m6i.large"]
    desired_size   = 2
    min_size       = 0
    max_size       = 3
    labels         = { lifecycle = "persistent", scalability = "steady" }
    taints         = []
  }
}

# ACR (pull-through cache — "" to disable)
acr_registry_url = "example.azurecr.io"

# VPC Endpoint
enable_eks_endpoint           = true

# Bedrock AgentCore
enable_agentcore_web_search   = true    # direct InvokeWebSearch grant; default true
enable_agentcore_gateway      = false   # gateway + connector target; default false
```

> **Note**: Ingress NLB, ALB, and CloudFront VPC Origin are configured in the infrastructure layer (`enable_ingress_nlb`, `enable_cloudfront_vpc_origin`).

### Deployment Steps

**With ACR credentials** (retrieves credentials from 1Password):

```bash
.scripts/deploy-with-acr.sh compute <environment> [1password-item] [deploy-args...]
```

**Without ACR** (standard deploy):

```bash
./scripts/deploy.sh compute <environment>
```

**Environments**: `dev`, `test`, `prod`, `sbx`

**Options**:
- `--auto-approve`: Skip interactive confirmation
- `--skip-plan`: Skip the plan step and apply directly

### Post-Deployment

1. Configure kubectl access:
   ```bash
   ./05-compute/scripts/setup-kubectl.sh
   ```

2. Verify cluster access:
   ```bash
   kubectl get nodes
   kubectl get namespaces
   ```

3. Deploy applications layer (AWS Load Balancer Controller + ingress controller with TargetGroupBindings):
   ```bash
   # AWS LB Controller registers ingress controller pod IPs into Terraform-managed target groups
   kubectl get targetgroupbindings -n unique
   ```

## Outputs

### EKS Cluster
- `eks_cluster_id`, `eks_cluster_arn`, `eks_cluster_name`, `eks_cluster_endpoint`, `eks_cluster_version`
- `eks_cluster_security_group_id`, `eks_node_security_group_id`
- `eks_node_group_ids`, `eks_node_group_arns` (maps keyed by pool name)

### ECR
- `ecr_repository_urls`, `ecr_repository_arns` (maps by repo name)
- `ecr_registry_url` (base ECR registry URL)
- `ecr_pull_through_cache_registry_urls`, `ecr_pull_through_cache_rule_ids`
- `ecr_image_scan_event_rule_arn`

### ACR
- `acr_secret_arn`, `acr_pull_through_cache_url`

### Pod Identity Roles
- `pod_identity_ebs_csi_role_arn`
- `pod_identity_cluster_secrets_role_arn`
- `pod_identity_assistants_core_role_arn`
- `pod_identity_cert_manager_route53_role_arn`
- `pod_identity_litellm_role_arn`
- `pod_identity_chat_role_arn`
- `pod_identity_ingestion_role_arn`
- `pod_identity_ingestion_worker_role_arn`
- `pod_identity_speech_role_arn`
- `pod_identity_aws_lb_controller_role_arn`

### VPC Endpoint
- `eks_endpoint_id`

### General
- `aws_region`, `aws_account_id`

## References

- [Amazon EKS Best Practices](https://aws.github.io/aws-eks-best-practices/)
- [EKS Access Entries](https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html)
- [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)
- [EKS Zonal Shift](https://docs.aws.amazon.com/eks/latest/userguide/zone-shift.html)
- [ECR Pull Through Cache](https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache.html)
- [AWS Load Balancer Controller](https://kubernetes-sigs.github.io/aws-load-balancer-controller/)
- [TargetGroupBinding](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/targetgroupbinding/targetgroupbinding/)
- [Terraform Write-Only Attributes](https://developer.hashicorp.com/terraform/language/values/variables#ephemeral-variables)
