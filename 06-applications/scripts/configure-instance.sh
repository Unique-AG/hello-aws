#!/usr/bin/env bash
# configure-instance.sh — Apply instance-specific values from instance-config.yaml
#
# Usage:
#   cd 06-applications
#   ./scripts/configure-instance.sh <env>
#   ./scripts/configure-instance.sh sbx
#
# Requires: yq (https://github.com/mikefarah/yq)
#
# This script is idempotent — safe to re-run. It tracks what values are
# currently applied (in <env>/.instance-applied.yaml) and replaces them with
# the values from <env>/instance-config.yaml.
#
# On first run against a fresh clone, the YAML files contain <PLACEHOLDER>
# tokens which are replaced with the real values from instance-config.yaml.
#
# Only files under the specified environment directory are modified — other
# environments on the same branch are not affected.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ------------------------------------------------------------------
# Environment argument
# ------------------------------------------------------------------
if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <env>"
  echo "  e.g. $0 sbx"
  exit 1
fi

ENV="$1"
ENV_DIR="$BASE_DIR/$ENV"
CONFIG="$ENV_DIR/instance-config.yaml"
STATE="$ENV_DIR/.instance-applied.yaml"

if [[ ! -d "$ENV_DIR" ]]; then
  echo "ERROR: Environment directory $ENV_DIR not found."
  exit 1
fi

# ------------------------------------------------------------------
# Preflight
# ------------------------------------------------------------------
if ! command -v yq &>/dev/null; then
  echo "ERROR: yq is required but not installed."
  echo "  brew install yq   OR   https://github.com/mikefarah/yq#install"
  exit 1
fi

if [[ ! -f "$CONFIG" ]]; then
  echo "ERROR: $CONFIG not found."
  echo "  cp instance-config.yaml.template $ENV/instance-config.yaml"
  echo "  # Edit $ENV/instance-config.yaml with your values"
  exit 1
fi

# ------------------------------------------------------------------
# Origin values (placeholder tokens for a fresh upstream clone)
# ------------------------------------------------------------------
origin_config() {
  cat <<'ORIGIN_EOF'
github:
  repoURL: "<GITHUB_REPO_URL>"
  targetRevision: "<GIT_TARGET_REVISION>"
domain:
  base: "<DOMAIN_BASE>"
  api: "<DOMAIN_API>"
  identity: "<DOMAIN_IDENTITY>"
  argocd: "<DOMAIN_ARGOCD>"
  dnsZone: "<DNS_ZONE>"
aws:
  region: "<AWS_REGION>"
  accountId: "<AWS_ACCOUNT_ID>"
  hostedZoneID: "<AWS_HOSTED_ZONE_ID>"
  kms:
    keyArn: "<KMS_KEY_ARN>"
  eks:
    clusterName: "<EKS_CLUSTER_NAME>"
    # Resource-name prefix, which is the cluster name without its eks- prefix.
    # Karpenter's discovery tags and its node role are named from it.
    namingPrefix: "<NAMING_PREFIX>"
  vpc:
    id: "<VPC_ID>"
  sandbox:
    subnetId: "<SANDBOX_SUBNET_ID>"
    nodeSecurityGroupId: "<EKS_NODE_SECURITY_GROUP_ID>"
    fargateSecurityGroupId: "<FARGATE_SANDBOX_SECURITY_GROUP_ID>"
    # unique-polyagent-001 (peer pods) or unique-polyagent-001-fargate (Fargate)
    templateName: "<SANDBOX_TEMPLATE_NAME>"
    podvmLaunchTemplateName: "<PODVM_LAUNCHTEMPLATE_NAME>"
    peerPodsRoleArn: "<PEER_PODS_ROLE_ARN>"
  efs:
    doclingModelsId: "<EFS_DOCLING_MODELS_ID>"
  connectivity:
    accountId: "<CONNECTIVITY_ACCOUNT_ID>"
  nlb:
    targetGroupHttpsArn: "<TARGET_GROUP_HTTPS_ARN>"
  redis:
    url: "<REDIS_URL>"
  bedrock:
    cohereEmbedV4ProfileId: "<BEDROCK_COHERE_EMBED_V4_PROFILE_ID>"
    claudeOpus55ProfileId: "<BEDROCK_CLAUDE_OPUS_5_5_PROFILE_ID>"
    gpt6AstraProfileId: "<BEDROCK_GPT_6_ASTRA_PROFILE_ID>"
    gpt6SolProfileId: "<BEDROCK_GPT_6_SOL_PROFILE_ID>"
    gpt6LunaProfileId: "<BEDROCK_GPT_6_LUNA_PROFILE_ID>"
    geoPrefix: "<BEDROCK_GEO_PREFIX>"
  prometheus:
    workspaceId: "<AMP_WORKSPACE_ID>"
    remoteWriteUrl: "<AMP_REMOTE_WRITE_URL>"
  observability:
    s3BucketName: "<OBSERVABILITY_S3_BUCKET_NAME>"
  ecr:
    primary:
      accountId: "000000000000"
      prefix: uniquecr
    thirdParty:
      accountId: "000000000000"
      prefix: uniquecr
data:
  # C2 or C3, chosen when the installation is set up (AWS-DAT-03). C3 only
  # where the installation may receive customer identifying data.
  classification: "<DATA_CLASSIFICATION>"
entra:
  # Staff SSO. All identifiers, not credentials: each needs an Entra token or
  # the cluster's federated service account before it does anything. The one
  # secret stays in Key Vault and is read by External Secrets.
  tenantId: "<ENTRA_TENANT_ID>"
  ssoClientId: "<ENTRA_SSO_CLIENT_ID>"
  readerClientId: "<ENTRA_READER_CLIENT_ID>"
  vaultUrl: "<AZURE_KEY_VAULT_URL>"
  secretName: "<ENTRA_SECRET_NAME>"
playbooks:
  # Where this installation's operational playbooks live, without a trailing
  # slash. The page numbers in the alert annotations are the ones Unique
  # publishes, so set this only once they are mirrored.
  baseUrl: "<PLAYBOOK_BASE_URL>"
zitadel:
  projectId: "<ZITADEL_PROJECT_ID>"
  clientId: "<ZITADEL_CLIENT_ID>"
  orgId: "<ZITADEL_ORG_ID>"
ORIGIN_EOF
}

# ------------------------------------------------------------------
# Determine "from" values (state file if exists, else origin defaults)
# ------------------------------------------------------------------
if [[ -f "$STATE" ]]; then
  FROM="$STATE"
  echo "Using previously applied state from $ENV/.instance-applied.yaml"
else
  FROM_TMP=$(mktemp)
  origin_config > "$FROM_TMP"
  FROM="$FROM_TMP"
  echo "No state file found — using placeholder tokens"
fi

# ------------------------------------------------------------------
# Helper: check if a value is a placeholder token
# ------------------------------------------------------------------
is_placeholder() { [[ "$1" == "<"*">" ]]; }

# ------------------------------------------------------------------
# Read "from" (current) values
# ------------------------------------------------------------------
FROM_REPO_URL=$(yq '.github.repoURL' "$FROM")
FROM_TARGET_REV=$(yq '.github.targetRevision' "$FROM")
FROM_DOMAIN_BASE=$(yq '.domain.base' "$FROM")
FROM_DOMAIN_API=$(yq '.domain.api' "$FROM")
FROM_DOMAIN_IDENTITY=$(yq '.domain.identity' "$FROM")
FROM_DOMAIN_ARGOCD=$(yq '.domain.argocd' "$FROM")
FROM_DNS_ZONE=$(yq '.domain.dnsZone' "$FROM")
FROM_AWS_REGION=$(yq '.aws.region' "$FROM")
FROM_AWS_ACCOUNT_ID=$(yq '.aws.accountId' "$FROM")
FROM_HOSTED_ZONE_ID=$(yq '.aws.hostedZoneID' "$FROM")
FROM_ECR_PRIMARY_ACCOUNT=$(yq '.aws.ecr.primary.accountId' "$FROM")
FROM_ECR_PRIMARY_PREFIX=$(yq '.aws.ecr.primary.prefix' "$FROM")
FROM_ECR_THIRDPARTY_ACCOUNT=$(yq '.aws.ecr.thirdParty.accountId' "$FROM")
FROM_ECR_THIRDPARTY_PREFIX=$(yq '.aws.ecr.thirdParty.prefix' "$FROM")
FROM_KMS_KEY_ARN=$(yq '.aws.kms.keyArn' "$FROM")
FROM_ENTRA_TENANT_ID=$(yq '.entra.tenantId // "<ENTRA_TENANT_ID>"' "$FROM")
FROM_ENTRA_SSO_CLIENT_ID=$(yq '.entra.ssoClientId // "<ENTRA_SSO_CLIENT_ID>"' "$FROM")
FROM_ENTRA_READER_CLIENT_ID=$(yq '.entra.readerClientId // "<ENTRA_READER_CLIENT_ID>"' "$FROM")
FROM_AZURE_KEY_VAULT_URL=$(yq '.entra.vaultUrl // "<AZURE_KEY_VAULT_URL>"' "$FROM")
FROM_ENTRA_SECRET_NAME=$(yq '.entra.secretName // "<ENTRA_SECRET_NAME>"' "$FROM")
FROM_EKS_CLUSTER_NAME=$(yq '.aws.eks.clusterName' "$FROM")
FROM_NAMING_PREFIX=$(yq '.aws.eks.namingPrefix // "<NAMING_PREFIX>"' "$FROM")
FROM_VPC_ID=$(yq '.aws.vpc.id' "$FROM")
FROM_SANDBOX_SUBNET_ID=$(yq '.aws.sandbox.subnetId // "<SANDBOX_SUBNET_ID>"' "$FROM")
FROM_PEER_PODS_SG_ID=$(yq '.aws.sandbox.securityGroupId // "<PEER_PODS_SECURITY_GROUP_ID>"' "$FROM")
FROM_FARGATE_SG_ID=$(yq '.aws.sandbox.fargateSecurityGroupId // "<FARGATE_SANDBOX_SECURITY_GROUP_ID>"' "$FROM")
FROM_SANDBOX_TEMPLATE=$(yq '.aws.sandbox.templateName // "<SANDBOX_TEMPLATE_NAME>"' "$FROM")
FROM_PODVM_LAUNCHTEMPLATE_NAME=$(yq '.aws.sandbox.podvmLaunchTemplateName // "<PODVM_LAUNCHTEMPLATE_NAME>"' "$FROM")
FROM_PODVM_AMI_ID=$(yq '.aws.sandbox.podvmAmiId // "<PODVM_AMI_ID>"' "$FROM")
FROM_PEER_PODS_ROLE_ARN=$(yq '.aws.sandbox.peerPodsRoleArn // "<PEER_PODS_ROLE_ARN>"' "$FROM")
FROM_EFS_DOCLING_MODELS_ID=$(yq '.aws.efs.doclingModelsId // "<EFS_DOCLING_MODELS_ID>"' "$FROM")
FROM_CONNECTIVITY_ACCOUNT_ID=$(yq '.aws.connectivity.accountId' "$FROM")
FROM_TG_HTTPS_ARN=$(yq '.aws.nlb.targetGroupHttpsArn' "$FROM")
FROM_REDIS_URL=$(yq '.aws.redis.url' "$FROM")
FROM_BEDROCK_COHERE_PROFILE_ID=$(yq '.aws.bedrock.cohereEmbedV4ProfileId' "$FROM")
FROM_BEDROCK_CLAUDE_OPUS_55_PROFILE_ID=$(yq '.aws.bedrock.claudeOpus55ProfileId // "<BEDROCK_CLAUDE_OPUS_5_5_PROFILE_ID>"' "$FROM")
FROM_BEDROCK_GPT6_ASTRA_PROFILE_ID=$(yq '.aws.bedrock.gpt6AstraProfileId // "<BEDROCK_GPT_6_ASTRA_PROFILE_ID>"' "$FROM")
FROM_BEDROCK_GPT6_SOL_PROFILE_ID=$(yq '.aws.bedrock.gpt6SolProfileId // "<BEDROCK_GPT_6_SOL_PROFILE_ID>"' "$FROM")
FROM_BEDROCK_GPT6_LUNA_PROFILE_ID=$(yq '.aws.bedrock.gpt6LunaProfileId // "<BEDROCK_GPT_6_LUNA_PROFILE_ID>"' "$FROM")
FROM_BEDROCK_GEO_PREFIX=$(yq '.aws.bedrock.geoPrefix // "<BEDROCK_GEO_PREFIX>"' "$FROM")
FROM_AMP_WORKSPACE_ID=$(yq '.aws.prometheus.workspaceId // "<AMP_WORKSPACE_ID>"' "$FROM")
FROM_AMP_REMOTE_WRITE_URL=$(yq '.aws.prometheus.remoteWriteUrl // "<AMP_REMOTE_WRITE_URL>"' "$FROM")
FROM_OBSERVABILITY_S3_BUCKET=$(yq '.aws.observability.s3BucketName // "<OBSERVABILITY_S3_BUCKET_NAME>"' "$FROM")
FROM_ZITADEL_PROJECT_ID=$(yq '.zitadel.projectId' "$FROM")
FROM_ZITADEL_CLIENT_ID=$(yq '.zitadel.clientId' "$FROM")
FROM_ZITADEL_ORG_ID=$(yq '.zitadel.orgId' "$FROM")

# Clean up temp file if used
[[ -v FROM_TMP ]] && rm -f "$FROM_TMP"

# Derived "from" values — handle placeholders vs real values
if is_placeholder "$FROM_AWS_REGION"; then
  # Placeholder mode: YAML files contain full placeholder tokens
  FROM_ECR_PRIMARY_FULL="<ECR_REGISTRY_PRIMARY>"
  FROM_ECR_THIRDPARTY_FULL="<ECR_REGISTRY_THIRDPARTY>"
  FROM_ECR_THIRDPARTY_BARE="<ECR_REGISTRY_THIRDPARTY_BARE>"
  FROM_ACR_URL="<ACR_REGISTRY_URL>"
else
  # Real values: construct ECR URLs from components
  FROM_ECR_PRIMARY="${FROM_ECR_PRIMARY_ACCOUNT}.dkr.ecr.${FROM_AWS_REGION}.amazonaws.com"
  FROM_ECR_THIRDPARTY="${FROM_ECR_THIRDPARTY_ACCOUNT}.dkr.ecr.${FROM_AWS_REGION}.amazonaws.com"
  FROM_ECR_PRIMARY_FULL="${FROM_ECR_PRIMARY}/${FROM_ECR_PRIMARY_PREFIX}"
  FROM_ECR_THIRDPARTY_FULL="${FROM_ECR_THIRDPARTY}/${FROM_ECR_THIRDPARTY_PREFIX}"
  FROM_ECR_THIRDPARTY_BARE="${FROM_ECR_THIRDPARTY}"
  FROM_ACR_URL="${FROM_ECR_PRIMARY_PREFIX}.azurecr.io"
fi

# ------------------------------------------------------------------
# Read "to" (desired) values from instance-config.yaml
# ------------------------------------------------------------------
TO_REPO_URL=$(yq '.github.repoURL' "$CONFIG")
TO_TARGET_REV=$(yq '.github.targetRevision' "$CONFIG")
TO_DOMAIN_BASE=$(yq '.domain.base' "$CONFIG")
TO_DOMAIN_API=$(yq '.domain.api' "$CONFIG")
TO_DOMAIN_IDENTITY=$(yq '.domain.identity' "$CONFIG")
TO_DOMAIN_ARGOCD=$(yq '.domain.argocd' "$CONFIG")
TO_DNS_ZONE=$(yq '.domain.dnsZone' "$CONFIG")
TO_AWS_REGION=$(yq '.aws.region' "$CONFIG")
TO_AWS_ACCOUNT_ID=$(yq '.aws.accountId' "$CONFIG")
TO_HOSTED_ZONE_ID=$(yq '.aws.hostedZoneID' "$CONFIG")
TO_ECR_PRIMARY_ACCOUNT=$(yq '.aws.ecr.primary.accountId' "$CONFIG")
TO_ECR_PRIMARY_PREFIX=$(yq '.aws.ecr.primary.prefix' "$CONFIG")
TO_ECR_THIRDPARTY_ACCOUNT=$(yq '.aws.ecr.thirdParty.accountId' "$CONFIG")
TO_ECR_THIRDPARTY_PREFIX=$(yq '.aws.ecr.thirdParty.prefix' "$CONFIG")
TO_KMS_KEY_ARN=$(yq '.aws.kms.keyArn' "$CONFIG")
TO_ENTRA_TENANT_ID=$(yq '.entra.tenantId // "<ENTRA_TENANT_ID>"' "$CONFIG")
TO_ENTRA_SSO_CLIENT_ID=$(yq '.entra.ssoClientId // "<ENTRA_SSO_CLIENT_ID>"' "$CONFIG")
TO_ENTRA_READER_CLIENT_ID=$(yq '.entra.readerClientId // "<ENTRA_READER_CLIENT_ID>"' "$CONFIG")
TO_AZURE_KEY_VAULT_URL=$(yq '.entra.vaultUrl // "<AZURE_KEY_VAULT_URL>"' "$CONFIG")
TO_ENTRA_SECRET_NAME=$(yq '.entra.secretName // "<ENTRA_SECRET_NAME>"' "$CONFIG")
TO_PLAYBOOK_BASE_URL=$(yq '.playbooks.baseUrl // "<PLAYBOOK_BASE_URL>"' "$CONFIG")
TO_DATA_CLASSIFICATION=$(yq '.data.classification // ""' "$CONFIG")
if [[ "$TO_DATA_CLASSIFICATION" != "C2" && "$TO_DATA_CLASSIFICATION" != "C3" ]]; then
  echo "ERROR: data.classification in $CONFIG must be C2 or C3, not '${TO_DATA_CLASSIFICATION}'."
  echo "       It tags the volumes under the search index, vector index and queue."
  exit 1
fi
TO_EKS_CLUSTER_NAME=$(yq '.aws.eks.clusterName' "$CONFIG")
TO_NAMING_PREFIX=$(yq '.aws.eks.namingPrefix // "<NAMING_PREFIX>"' "$CONFIG")
TO_VPC_ID=$(yq '.aws.vpc.id' "$CONFIG")
TO_SANDBOX_SUBNET_ID=$(yq '.aws.sandbox.subnetId // "<SANDBOX_SUBNET_ID>"' "$CONFIG")
TO_PEER_PODS_SG_ID=$(yq '.aws.sandbox.securityGroupId // "<PEER_PODS_SECURITY_GROUP_ID>"' "$CONFIG")
TO_FARGATE_SG_ID=$(yq '.aws.sandbox.fargateSecurityGroupId // "<FARGATE_SANDBOX_SECURITY_GROUP_ID>"' "$CONFIG")
TO_SANDBOX_TEMPLATE=$(yq '.aws.sandbox.templateName // "<SANDBOX_TEMPLATE_NAME>"' "$CONFIG")
TO_PODVM_LAUNCHTEMPLATE_NAME=$(yq '.aws.sandbox.podvmLaunchTemplateName // "<PODVM_LAUNCHTEMPLATE_NAME>"' "$CONFIG")
TO_PODVM_AMI_ID=$(yq '.aws.sandbox.podvmAmiId // "<PODVM_AMI_ID>"' "$CONFIG")
TO_PEER_PODS_ROLE_ARN=$(yq '.aws.sandbox.peerPodsRoleArn // "<PEER_PODS_ROLE_ARN>"' "$CONFIG")
TO_EFS_DOCLING_MODELS_ID=$(yq '.aws.efs.doclingModelsId // "<EFS_DOCLING_MODELS_ID>"' "$CONFIG")
TO_CONNECTIVITY_ACCOUNT_ID=$(yq '.aws.connectivity.accountId' "$CONFIG")
TO_TG_HTTPS_ARN=$(yq '.aws.nlb.targetGroupHttpsArn' "$CONFIG")
TO_REDIS_URL=$(yq '.aws.redis.url' "$CONFIG")
TO_BEDROCK_COHERE_PROFILE_ID=$(yq '.aws.bedrock.cohereEmbedV4ProfileId' "$CONFIG")
TO_BEDROCK_CLAUDE_OPUS_55_PROFILE_ID=$(yq '.aws.bedrock.claudeOpus55ProfileId // "<BEDROCK_CLAUDE_OPUS_5_5_PROFILE_ID>"' "$CONFIG")
TO_BEDROCK_GPT6_ASTRA_PROFILE_ID=$(yq '.aws.bedrock.gpt6AstraProfileId // "<BEDROCK_GPT_6_ASTRA_PROFILE_ID>"' "$CONFIG")
TO_BEDROCK_GPT6_SOL_PROFILE_ID=$(yq '.aws.bedrock.gpt6SolProfileId // "<BEDROCK_GPT_6_SOL_PROFILE_ID>"' "$CONFIG")
TO_BEDROCK_GPT6_LUNA_PROFILE_ID=$(yq '.aws.bedrock.gpt6LunaProfileId // "<BEDROCK_GPT_6_LUNA_PROFILE_ID>"' "$CONFIG")
TO_BEDROCK_GEO_PREFIX=$(yq '.aws.bedrock.geoPrefix // "<BEDROCK_GEO_PREFIX>"' "$CONFIG")
TO_AMP_WORKSPACE_ID=$(yq '.aws.prometheus.workspaceId // "<AMP_WORKSPACE_ID>"' "$CONFIG")
TO_AMP_REMOTE_WRITE_URL=$(yq '.aws.prometheus.remoteWriteUrl // "<AMP_REMOTE_WRITE_URL>"' "$CONFIG")
TO_OBSERVABILITY_S3_BUCKET=$(yq '.aws.observability.s3BucketName // "<OBSERVABILITY_S3_BUCKET_NAME>"' "$CONFIG")
TO_ZITADEL_PROJECT_ID=$(yq '.zitadel.projectId' "$CONFIG")
TO_ZITADEL_CLIENT_ID=$(yq '.zitadel.clientId' "$CONFIG")
TO_ZITADEL_ORG_ID=$(yq '.zitadel.orgId' "$CONFIG")

# Derived "to" values (always real — instance-config has actual values)
TO_ECR_PRIMARY="${TO_ECR_PRIMARY_ACCOUNT}.dkr.ecr.${TO_AWS_REGION}.amazonaws.com"
TO_ECR_THIRDPARTY="${TO_ECR_THIRDPARTY_ACCOUNT}.dkr.ecr.${TO_AWS_REGION}.amazonaws.com"
TO_ECR_PRIMARY_FULL="${TO_ECR_PRIMARY}/${TO_ECR_PRIMARY_PREFIX}"
TO_ECR_THIRDPARTY_FULL="${TO_ECR_THIRDPARTY}/${TO_ECR_THIRDPARTY_PREFIX}"

# ACR (Azure Container Registry) derived values — for tfvars ECR pull-through cache entries
TO_ACR_URL="${TO_ECR_PRIMARY_PREFIX}.azurecr.io"
TO_ACR_ALIAS="$TO_ECR_PRIMARY_PREFIX"

# ------------------------------------------------------------------
# Helper: sed replacement (portable macOS + Linux)
# ------------------------------------------------------------------
do_sed() {
  local pattern="$1"
  shift
  if [[ "$(uname)" == "Darwin" ]]; then
    sed -i '' "$pattern" "$@"
  else
    sed -i "$pattern" "$@"
  fi
}

# Set every data:Classification= tag to the class the owner chose, whatever
# the tag holds now. Normalised rather than diffed from a previous value: the
# state file is git-ignored, so a clone of a deploy branch can carry a rendered
# tag with no record of what it was, and a diff would have nothing to match.
# Anchored on the whole tag, so the bare C2 in EC2NodeClass is never touched.
set_classification_tags() {
  local new="$1"
  while IFS= read -r -d '' file; do
    if grep -q 'data:Classification=' "$file"; then
      do_sed "s|data:Classification=[A-Za-z0-9<>_-]*|data:Classification=${new}|g" "$file"
    fi
  done < <(find "$ENV_DIR" -name '*.yaml' \
    -not -name 'instance-config.yaml' \
    -not -name '.instance-applied.yaml' \
    -print0)
}

# Point every playbook annotation at the installation's root, whatever it
# holds now: the token on a fresh clone, a previous root, or the relative path
# left by an empty one. The page number is kept and only the root rewritten.
#
# Normalised rather than diffed from the previous value, for the same reason as
# the classification tag: the state file is git-ignored, so the old root is not
# knowable. An empty old root is worse than unknowable — it would hand sed an
# empty expression, which it rejects, aborting before the state is saved and
# leaving the environment half written.
#
# An empty new root restores the token rather than writing a bare path, so the
# unset state is visibly unset and can be set later.
set_playbook_root() {
  local new="${1:-}"
  [[ -z "$new" ]] && new="<PLAYBOOK_BASE_URL>"
  local esc
  esc=$(printf '%s\n' "$new" | sed 's/[&|]/\\&/g')

  while IFS= read -r -d '' file; do
    if grep -qE '(runbook_url|playbook_url): "[^"]*/[0-9]+"' "$file"; then
      do_sed "s|runbook_url: \"[^\"]*/\([0-9][0-9]*\)\"|runbook_url: \"${esc}/\1\"|g" "$file"
      do_sed "s|playbook_url: \"[^\"]*/\([0-9][0-9]*\)\"|playbook_url: \"${esc}/\1\"|g" "$file"
    fi
  done < <(find "$ENV_DIR" -name '*.yaml' \
    -not -name 'instance-config.yaml' \
    -not -name '.instance-applied.yaml' \
    -print0)
}

# Replace a string in all YAML files under the environment directory
# (excluding instance-config.yaml and .instance-applied.yaml)
replace_all() {
  local old="$1"
  local new="$2"

  # An empty search matches every line and reaches sed as an empty
  # expression, which it rejects — aborting the run before the state is
  # saved, so every retry fails the same way. A caller with nothing to
  # search for has nothing to do.
  if [[ -z "$old" || "$old" == "$new" ]]; then
    return 0
  fi

  # Escape special characters for sed
  local old_escaped new_escaped
  old_escaped=$(printf '%s\n' "$old" | sed 's/[&/\]/\\&/g')
  new_escaped=$(printf '%s\n' "$new" | sed 's/[&/\]/\\&/g')

  while IFS= read -r -d '' file; do
    if grep -qF "$old" "$file"; then
      do_sed "s|${old_escaped}|${new_escaped}|g" "$file"
    fi
  done < <(find "$ENV_DIR" -name '*.yaml' \
    -not -name 'instance-config.yaml' \
    -not -name '.instance-applied.yaml' \
    -print0)
}

# Replace a string in all tfvars files under the project's terraform layer
# environment directories (e.g., 03-infrastructure/terraform/environments/sbx/)
# plus the repository-root common.auto.tfvars, which carries cross-layer values
# such as acr_registry_url. The root file must be covered too: the ECR
# pull-through cache entries in 05-compute only take effect when they match
# acr_registry_url exactly, so the two have to be rewritten in lockstep.
PROJECT_ROOT="$(cd "$BASE_DIR/.." && pwd)"
replace_all_tfvars() {
  local old="$1"
  local new="$2"

  if [[ "$old" == "$new" ]]; then
    return 0
  fi

  local old_escaped new_escaped
  old_escaped=$(printf '%s\n' "$old" | sed 's/[&/\]/\\&/g')
  new_escaped=$(printf '%s\n' "$new" | sed 's/[&/\]/\\&/g')

  while IFS= read -r -d '' file; do
    if grep -qF "$old" "$file"; then
      do_sed "s|${old_escaped}|${new_escaped}|g" "$file"
    fi
  done < <(
    find "$PROJECT_ROOT" -path "*/terraform/environments/$ENV/*.auto.tfvars" -print0
    if [[ -f "$PROJECT_ROOT/common.auto.tfvars" ]]; then
      printf '%s\0' "$PROJECT_ROOT/common.auto.tfvars"
    fi
  )
}

# ------------------------------------------------------------------
# Apply replacements (order matters — longest/most-specific first)
# ------------------------------------------------------------------
echo "Configuring $ENV from $CONFIG ..."

# Staff SSO is all five values or none, checked before the first replacement.
# An exit part way through leaves the manifests changed and the state unsaved,
# after which the next run searches for values the files no longer hold.
ENTRA_SET=""
for v in "$TO_ENTRA_TENANT_ID" "$TO_ENTRA_SSO_CLIENT_ID" "$TO_ENTRA_READER_CLIENT_ID" \
         "$TO_AZURE_KEY_VAULT_URL" "$TO_ENTRA_SECRET_NAME"; do
  [[ -n "$v" && "$v" != "<"*">" ]] && ENTRA_SET="yes"
done
if [[ -n "$ENTRA_SET" ]]; then
  for v in tenantId:"$TO_ENTRA_TENANT_ID" ssoClientId:"$TO_ENTRA_SSO_CLIENT_ID" \
           readerClientId:"$TO_ENTRA_READER_CLIENT_ID" vaultUrl:"$TO_AZURE_KEY_VAULT_URL" \
           secretName:"$TO_ENTRA_SECRET_NAME"; do
    if [[ -z "${v#*:}" || "${v#*:}" == "<"*">" ]]; then
      echo "ERROR: entra.${v%%:*} in $CONFIG is empty while the other Entra values are set."
      echo "       Set all five, or none of them to leave staff SSO unconfigured."
      exit 1
    fi
  done
fi

# 0. Literal placeholders. A file carried over from main arrives templated, but every
# derived "from" below is already the real value, so only a literal pass matches it.
echo "  Placeholder tokens ..."
replace_all "<ECR_REGISTRY_PRIMARY>" "$TO_ECR_PRIMARY_FULL"
replace_all "<ECR_REGISTRY_THIRDPARTY_BARE>" "$TO_ECR_THIRDPARTY"
replace_all "<REDIS_URL>" "$TO_REDIS_URL"
replace_all "<BEDROCK_COHERE_EMBED_V4_PROFILE_ID>" "$TO_BEDROCK_COHERE_PROFILE_ID"
replace_all "<BEDROCK_CLAUDE_OPUS_5_5_PROFILE_ID>" "$TO_BEDROCK_CLAUDE_OPUS_55_PROFILE_ID"
replace_all "<BEDROCK_GPT_6_ASTRA_PROFILE_ID>" "$TO_BEDROCK_GPT6_ASTRA_PROFILE_ID"
replace_all "<BEDROCK_GPT_6_SOL_PROFILE_ID>" "$TO_BEDROCK_GPT6_SOL_PROFILE_ID"
replace_all "<BEDROCK_GPT_6_LUNA_PROFILE_ID>" "$TO_BEDROCK_GPT6_LUNA_PROFILE_ID"
replace_all "<AWS_ACCOUNT_ID>" "$TO_AWS_ACCOUNT_ID"
replace_all "<AWS_REGION>" "$TO_AWS_REGION"

# 1. ECR registries (full registry URL including prefix — must be before region replacement)
echo "  ECR primary registry ..."
replace_all "$FROM_ECR_PRIMARY_FULL" "$TO_ECR_PRIMARY_FULL"

echo "  ECR third-party registry ..."
replace_all "$FROM_ECR_THIRDPARTY_FULL" "$TO_ECR_THIRDPARTY_FULL"

# Also handle bare registry references (without prefix, e.g. in _common.yaml)
echo "  ECR third-party bare registry ..."
replace_all "$FROM_ECR_THIRDPARTY_BARE" "$TO_ECR_THIRDPARTY"

# The overlays name the ACR registry directly; the tfvars copy is rewritten below.
echo "  ACR registry URL ..."
replace_all "$FROM_ACR_URL" "$TO_ACR_URL"
# A token introduced after an instance was configured is not covered by the
# derived "from" above, which no-ops when the prefix is unchanged.
replace_all "<ACR_REGISTRY_URL>" "$TO_ACR_URL"
# Unconditional for the same reason: on a reconfigure the derived FROM is the
# real hostname, so a newly added token would never be matched.
replace_all "<ECR_REGISTRY_THIRDPARTY_BARE>" "$TO_ECR_THIRDPARTY"

# 2. Redis URL (before region, since URL contains region)
echo "  Redis URL ..."
replace_all "$FROM_REDIS_URL" "$TO_REDIS_URL"

# 3. Target group ARNs (before region, since ARNs contain region)
echo "  NLB target group HTTPS ARN ..."
replace_all "$FROM_TG_HTTPS_ARN" "$TO_TG_HTTPS_ARN"

# 3. KMS key ARN (before region, since ARN contains region)
echo "  KMS key ARN ..."
replace_all "<KMS_KEY_ARN>" "$TO_KMS_KEY_ARN"
replace_all "$FROM_KMS_KEY_ARN" "$TO_KMS_KEY_ARN"

# 3a1. Playbook root.
echo "  Playbook base URL ..."
set_playbook_root "$TO_PLAYBOOK_BASE_URL"

# 3a. Data classification.
echo "  Data classification ..."
set_classification_tags "$TO_DATA_CLASSIFICATION"

# 3a2. Staff SSO identifiers.
if [[ -z "$ENTRA_SET" ]]; then
  # Staff SSO is optional, and turning it back off has to undo the rendering:
  # leaving the identifiers in the manifests while the state records none of
  # them leaves nothing for a later run to find and replace.
  echo "  Entra staff SSO ... not configured, returning the placeholders"
  # The secret name goes back first. It is the only one of the five that is
  # free text, so it is the only one that could appear inside a token written
  # by the others — a name of ENTRA would otherwise be found again inside the
  # placeholders just written and corrupt them. The rest are identifiers and a
  # URL, neither of which can be a substring of an upper-case token.
  replace_all "${FROM_ENTRA_SECRET_NAME}" "<ENTRA_SECRET_NAME>"
  replace_all "${FROM_ENTRA_SSO_CLIENT_ID}" "<ENTRA_SSO_CLIENT_ID>"
  replace_all "${FROM_ENTRA_READER_CLIENT_ID}" "<ENTRA_READER_CLIENT_ID>"
  replace_all "${FROM_ENTRA_TENANT_ID}" "<ENTRA_TENANT_ID>"
  replace_all "${FROM_AZURE_KEY_VAULT_URL}" "<AZURE_KEY_VAULT_URL>"
else
echo "  Entra staff SSO ..."

# Through sentinels, as the cluster name and naming prefix are. These are two
# identifiers of the same shape, and one installation's new value can be
# another's old one: writing them in sequence lets the second pass rewrite
# what the first just wrote, and both fields end up holding the reader. Every
# value goes to a sentinel first and is resolved after, so no pass can see
# what another wrote.
SSO_CLIENT_SENTINEL="__ENTRA_SSO_CLIENT_ID_SENTINEL__"
READER_CLIENT_SENTINEL="__ENTRA_READER_CLIENT_ID_SENTINEL__"
TENANT_SENTINEL="__ENTRA_TENANT_ID_SENTINEL__"

replace_all "<ENTRA_SSO_CLIENT_ID>" "$SSO_CLIENT_SENTINEL"
replace_all "${FROM_ENTRA_SSO_CLIENT_ID}" "$SSO_CLIENT_SENTINEL"
replace_all "<ENTRA_READER_CLIENT_ID>" "$READER_CLIENT_SENTINEL"
replace_all "${FROM_ENTRA_READER_CLIENT_ID}" "$READER_CLIENT_SENTINEL"
replace_all "<ENTRA_TENANT_ID>" "$TENANT_SENTINEL"
replace_all "${FROM_ENTRA_TENANT_ID}" "$TENANT_SENTINEL"

replace_all "$SSO_CLIENT_SENTINEL" "${TO_ENTRA_SSO_CLIENT_ID}"
replace_all "$READER_CLIENT_SENTINEL" "${TO_ENTRA_READER_CLIENT_ID}"
replace_all "$TENANT_SENTINEL" "${TO_ENTRA_TENANT_ID}"

# These two cannot be mistaken for each other or for an identifier.
replace_all "<AZURE_KEY_VAULT_URL>" "${TO_AZURE_KEY_VAULT_URL}"
replace_all "${FROM_AZURE_KEY_VAULT_URL}" "${TO_AZURE_KEY_VAULT_URL}"
replace_all "<ENTRA_SECRET_NAME>" "${TO_ENTRA_SECRET_NAME}"
replace_all "${FROM_ENTRA_SECRET_NAME}" "${TO_ENTRA_SECRET_NAME}"
fi

# 3b. Bedrock inference profile ID (before account ID and region, since ARN contains both)
echo "  Bedrock Cohere Embed v4 profile ID ..."
replace_all "$FROM_BEDROCK_COHERE_PROFILE_ID" "$TO_BEDROCK_COHERE_PROFILE_ID"
echo "  Bedrock chat model profile IDs ..."
replace_all "$FROM_BEDROCK_CLAUDE_OPUS_55_PROFILE_ID" "$TO_BEDROCK_CLAUDE_OPUS_55_PROFILE_ID"
replace_all "$FROM_BEDROCK_GPT6_ASTRA_PROFILE_ID" "$TO_BEDROCK_GPT6_ASTRA_PROFILE_ID"
replace_all "$FROM_BEDROCK_GPT6_SOL_PROFILE_ID" "$TO_BEDROCK_GPT6_SOL_PROFILE_ID"
replace_all "$FROM_BEDROCK_GPT6_LUNA_PROFILE_ID" "$TO_BEDROCK_GPT6_LUNA_PROFILE_ID"

# 3b-2. Bedrock cross-region profile prefix, in context: the bare value (us, eu) is too
# short to substitute on its own.
echo "  Bedrock cross-region profile prefix ..."
# Unconditional first: on a reconfigure the derived FROM is the real prefix, so the
# placeholder would never be matched by the FROM->TO passes that follow.
replace_all "bedrock/<BEDROCK_GEO_PREFIX>." "bedrock/${TO_BEDROCK_GEO_PREFIX}."
replace_all "bedrock/${FROM_BEDROCK_GEO_PREFIX}.anthropic." "bedrock/${TO_BEDROCK_GEO_PREFIX}.anthropic."
replace_all "bedrock/${FROM_BEDROCK_GEO_PREFIX}.openai." "bedrock/${TO_BEDROCK_GEO_PREFIX}.openai."

# 3c. Prometheus / Observability (before region and account, since URLs contain both)
echo "  AMP remote write URL ..."
replace_all "$FROM_AMP_REMOTE_WRITE_URL" "$TO_AMP_REMOTE_WRITE_URL"

echo "  AMP workspace ID ..."
replace_all "$FROM_AMP_WORKSPACE_ID" "$TO_AMP_WORKSPACE_ID"

echo "  Observability S3 bucket ..."
replace_all "$FROM_OBSERVABILITY_S3_BUCKET" "$TO_OBSERVABILITY_S3_BUCKET"

# 3d. AWS account ID (before region, since ARNs contain both)
echo "  AWS account ID ..."
replace_all "$FROM_AWS_ACCOUNT_ID" "$TO_AWS_ACCOUNT_ID"

# 3. Repository URL (before domain, since URL contains github.com not our domain)
echo "  Repository URL ..."
replace_all "$FROM_REPO_URL" "$TO_REPO_URL"

# 4. Target revision in app specs
if [[ "$FROM_TARGET_REV" != "$TO_TARGET_REV" ]]; then
  echo "  Target revision ..."
  while IFS= read -r -d '' file; do
    if grep -qF "$TO_REPO_URL" "$file" || grep -qF "targetRevision:" "$file" || grep -qF "revision:" "$file"; then
      do_sed "s|revision: ${FROM_TARGET_REV}|revision: ${TO_TARGET_REV}|g" "$file"
      do_sed "s|targetRevision: ${FROM_TARGET_REV}|targetRevision: ${TO_TARGET_REV}|g" "$file"
    fi
  done < <(find "$ENV_DIR" -name '*.yaml' \
    -not -name 'instance-config.yaml' \
    -not -name '.instance-applied.yaml' \
    -print0)
fi

# 5. Domains (longest/most-specific first to avoid partial matches)
echo "  ArgoCD domain ..."
replace_all "$FROM_DOMAIN_ARGOCD" "$TO_DOMAIN_ARGOCD"

echo "  API domain ..."
replace_all "$FROM_DOMAIN_API" "$TO_DOMAIN_API"

echo "  Identity domain ..."
replace_all "$FROM_DOMAIN_IDENTITY" "$TO_DOMAIN_IDENTITY"

echo "  Base domain ..."
replace_all "$FROM_DOMAIN_BASE" "$TO_DOMAIN_BASE"

echo "  DNS zone ..."
replace_all "$FROM_DNS_ZONE" "$TO_DNS_ZONE"

# 6. AWS region (standalone references not already handled by ECR/KMS replacement)
echo "  AWS region ..."
replace_all "$FROM_AWS_REGION" "$TO_AWS_REGION"

# 7. Hosted zone ID
echo "  Hosted zone ID ..."
replace_all "$FROM_HOSTED_ZONE_ID" "$TO_HOSTED_ZONE_ID"

# 8. EKS cluster name
echo "  EKS cluster name ..."
# Two hazards here, so neither value is replaced directly.
#
# A file added by an upgrade still carries the literal tokens, and when the
# saved and desired values already match, replace_all returns before touching
# them. So the tokens are replaced whether or not the value changed.
#
# And a new prefix containing the old one would be applied twice to text the
# previous pass just wrote: uq-x -> new-uq-x turns new-uq-x into new-new-uq-x.
# A sentinel per value means each is written exactly once, at the end.
CLUSTER_SENTINEL="__EKS_CLUSTER_NAME_SENTINEL__"
PREFIX_SENTINEL="__NAMING_PREFIX_SENTINEL__"
replace_all "<EKS_CLUSTER_NAME>" "$CLUSTER_SENTINEL"
replace_all "$FROM_EKS_CLUSTER_NAME" "$CLUSTER_SENTINEL"
replace_all "<NAMING_PREFIX>" "$PREFIX_SENTINEL"
replace_all "$FROM_NAMING_PREFIX" "$PREFIX_SENTINEL"
replace_all "$PREFIX_SENTINEL" "$TO_NAMING_PREFIX"
replace_all "$CLUSTER_SENTINEL" "$TO_EKS_CLUSTER_NAME"

# 9. VPC ID
echo "  VPC ID ..."
replace_all "$FROM_VPC_ID" "$TO_VPC_ID"

# 9a. Conduct sandbox pod VM placement
echo "  sandbox pod VM subnet, security group, AMI ..."
replace_all "$FROM_SANDBOX_SUBNET_ID" "$TO_SANDBOX_SUBNET_ID"
replace_all "$FROM_PEER_PODS_SG_ID" "$TO_PEER_PODS_SG_ID"
replace_all "$FROM_FARGATE_SG_ID" "$TO_FARGATE_SG_ID"
replace_all "$FROM_SANDBOX_TEMPLATE" "$TO_SANDBOX_TEMPLATE"
replace_all "$FROM_PODVM_LAUNCHTEMPLATE_NAME" "$TO_PODVM_LAUNCHTEMPLATE_NAME"
replace_all "$FROM_PODVM_AMI_ID" "$TO_PODVM_AMI_ID"
replace_all "$FROM_PEER_PODS_ROLE_ARN" "$TO_PEER_PODS_ROLE_ARN"

# 9b. EFS Docling models file system ID
echo "  EFS Docling models ID ..."
replace_all "$FROM_EFS_DOCLING_MODELS_ID" "$TO_EFS_DOCLING_MODELS_ID"

# 10. Zitadel IDs
echo "  Zitadel project ID ..."
replace_all "$FROM_ZITADEL_PROJECT_ID" "$TO_ZITADEL_PROJECT_ID"

echo "  Zitadel client ID ..."
replace_all "$FROM_ZITADEL_CLIENT_ID" "$TO_ZITADEL_CLIENT_ID"

echo "  Zitadel org ID ..."
replace_all "$FROM_ZITADEL_ORG_ID" "$TO_ZITADEL_ORG_ID"

# ------------------------------------------------------------------
# Terraform layer config replacements (00-config.auto.tfvars)
# ------------------------------------------------------------------
echo ""
echo "Configuring Terraform layer configs ..."

# Tfvars files use concrete dummy values on main (not angle-bracket tokens).
# Determine the correct "from" values based on whether state exists.
if [[ -f "$STATE" ]]; then
  # State exists: tfvars were previously configured with real values
  TFVARS_FROM_DOMAIN_BASE="$FROM_DOMAIN_BASE"
  TFVARS_FROM_CONNECTIVITY_ACCOUNT_ID="$FROM_CONNECTIVITY_ACCOUNT_ID"
  TFVARS_FROM_ACR_URL="${FROM_ECR_PRIMARY_PREFIX}.azurecr.io"
  TFVARS_FROM_ACR_ALIAS="$FROM_ECR_PRIMARY_PREFIX"
else
  # Fresh clone: tfvars contain these example/dummy values
  TFVARS_FROM_DOMAIN_BASE="sbx.example.com"
  TFVARS_FROM_CONNECTIVITY_ACCOUNT_ID="000000000000"
  TFVARS_FROM_ACR_URL="example.azurecr.io"
  TFVARS_FROM_ACR_ALIAS="example"
fi

# Order matters: replace domain first (sbx.example.com contains "example"),
# then ACR URL (example.azurecr.io contains "example"), then ACR alias last.
echo "  Base domain (tfvars) ..."
replace_all_tfvars "$TFVARS_FROM_DOMAIN_BASE" "$TO_DOMAIN_BASE"

echo "  Connectivity account ID ..."
replace_all_tfvars "$TFVARS_FROM_CONNECTIVITY_ACCOUNT_ID" "$TO_CONNECTIVITY_ACCOUNT_ID"

echo "  ACR registry URL ..."
replace_all_tfvars "$TFVARS_FROM_ACR_URL" "$TO_ACR_URL"

echo "  ACR alias ..."
replace_all_tfvars "$TFVARS_FROM_ACR_ALIAS" "$TO_ACR_ALIAS"

# ------------------------------------------------------------------
# Enable Bedrock marketplace model agreements
# ------------------------------------------------------------------
# Third-party models (e.g., Cohere) require a marketplace agreement before use.
# This is idempotent — already-accepted agreements are silently skipped.
echo ""
echo "Enabling Bedrock marketplace model agreements ..."
BEDROCK_MODELS_REQUIRING_AGREEMENT=(
  "anthropic.claude-opus-5-5"
  "openai.gpt-6-astra"
  "openai.gpt-6-sol"
  "openai.gpt-6-luna"
  "cohere.embed-v4:0"
)
for model_id in "${BEDROCK_MODELS_REQUIRING_AGREEMENT[@]}"; do
  # Check if agreement exists
  AVAILABILITY=$(aws bedrock get-foundation-model-availability --model-id "$model_id" --region "$TO_AWS_REGION" \
    --query "agreementAvailability.status" --output text 2>/dev/null || echo "UNKNOWN")
  if [ "$AVAILABILITY" = "AVAILABLE" ]; then
    echo "  $model_id: already enabled"
  elif [ "$AVAILABILITY" = "NOT_AVAILABLE" ]; then
    echo "  $model_id: accepting marketplace agreement ..."
    OFFER_TOKEN=$(aws bedrock list-foundation-model-agreement-offers --model-id "$model_id" --region "$TO_AWS_REGION" \
      --query "offers[0].offerToken" --output text 2>/dev/null)
    if [ -n "$OFFER_TOKEN" ] && [ "$OFFER_TOKEN" != "None" ]; then
      aws bedrock create-foundation-model-agreement --model-id "$model_id" --offer-token "$OFFER_TOKEN" \
        --region "$TO_AWS_REGION" >/dev/null 2>&1 && echo "  $model_id: ✓ agreement accepted" || echo "  $model_id: ✗ failed to accept"
    else
      echo "  $model_id: ✗ no offer token available"
    fi
  else
    echo "  $model_id: status=$AVAILABILITY (skipping)"
  fi
done

# ------------------------------------------------------------------
# Save applied state
# ------------------------------------------------------------------
cp "$CONFIG" "$STATE"
echo ""
echo "Done. State saved to $ENV/.instance-applied.yaml"
echo "Run ./scripts/validate-instance.sh $ENV to verify."
