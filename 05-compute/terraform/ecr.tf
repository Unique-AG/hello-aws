#######################################
# ECR Repositories
#######################################
#
# Amazon Elastic Container Registry (ECR) repositories
# for storing container images.
#
# ECR is configured as a pull-through cache to cache
# images from upstream registries (Docker Hub, public ECR, etc.)
#######################################

resource "aws_ecr_repository" "main" {
  #checkov:skip=CKV_AWS_163: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_51: see docs/security-baseline.md
  for_each = {
    for repo in var.ecr_repositories : repo.name => repo
  }

  name                 = "${module.naming.id}-${each.value.name}"
  image_tag_mutability = each.value.image_tag_mutability

  image_scanning_configuration {
    scan_on_push = each.value.scan_on_push
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = local.infrastructure.kms_key_arn
  }

  tags = {
    Name = "${module.naming.id}-${each.value.name}"
  }
}

#######################################
# ECR Registry Scanning Configuration
#######################################
#
# The landing zone owns this registry-level setting now. Forgotten rather than
# destroyed: destroying the resource resets the registry to BASIC.
#######################################

removed {
  from = aws_ecr_registry_scanning_configuration.main

  lifecycle {
    destroy = false
  }
}

#######################################
# ECR Repository Creation Template
#######################################
#
# Repository creation templates define default settings for repositories
# created via pull-through cache. This ensures cached images are scanned
# and follow security best practices.
#
# Note: Repository creation templates are configured via AWS Console or CLI:
#   aws ecr put-registry-policy --policy-text file://policy.json
#
# The template should enable:
#   - Image scanning (enhanced scanning)
#   - KMS encryption
#   - Lifecycle policies (optional)
#
# See README.md for manual configuration steps.
#######################################

#######################################
# ECR Image Scanning EventBridge Integration
#######################################
#
# EventBridge rules to capture ECR image scanning findings
# and send them to Security Hub or other security services.
#######################################

# EventBridge rule for ECR image scan findings
resource "aws_cloudwatch_event_rule" "ecr_image_scan" {
  name        = "${module.naming.id}-ecr-image-scan"
  description = "Capture ECR image scanning findings"

  event_pattern = jsonencode({
    source      = ["aws.ecr"]
    detail-type = ["ECR Image Scan"]
    detail = {
      "scan-status" = ["COMPLETE"]
      "finding-severity-counts" = {
        CRITICAL = [{ "exists" : true }]
        HIGH     = [{ "exists" : true }]
      }
    }
  })

  tags = {
    Name = "${module.naming.id}-ecr-image-scan-rule"
  }
}

# EventBridge rule target - SNS topic for notifications (optional)
# Uncomment and configure if you want SNS notifications for scan findings
# resource "aws_sns_topic" "ecr_scan_findings" {
#   name = "${module.naming.id}-ecr-scan-findings"
#   kms_master_key_id = local.infrastructure.kms_key_id
#   tags = local.tags
# }
#
# resource "aws_cloudwatch_event_target" "ecr_scan_sns" {
#   rule      = aws_cloudwatch_event_rule.ecr_image_scan.name
#   target_id = "SendToSNS"
#   arn       = aws_sns_topic.ecr_scan_findings.arn
# }

# ECR Lifecycle Policy
resource "aws_ecr_lifecycle_policy" "main" {
  for_each = {
    for repo in var.ecr_repositories : repo.name => repo
    if repo.lifecycle_policy != null
  }

  repository = aws_ecr_repository.main[each.key].name

  policy = each.value.lifecycle_policy
}

# Default ECR Lifecycle Policy (if provided)
resource "aws_ecr_lifecycle_policy" "default" {
  for_each = {
    for repo in var.ecr_repositories : repo.name => repo
    if repo.lifecycle_policy == null && var.ecr_lifecycle_policy != null
  }

  repository = aws_ecr_repository.main[each.key].name

  policy = var.ecr_lifecycle_policy
}

#######################################
# ECR Pull Through Cache Rules
#######################################
#
# Pull-through cache rules allow ECR to cache images from
# upstream registries (Docker Hub, public ECR, Azure Container Registry, etc.)
# This reduces external registry dependencies and improves
# pull performance and reliability.
#
# Note: This is a registry-level configuration that applies
# to all repositories in the account.
#
# For authenticated registries (Docker Hub, ACR), credentials must be stored
# in AWS Secrets Manager with the pattern: ecr-pullthroughcache/<registry-url>
# Secret value: JSON with "username" and "accessToken" fields -- ECR rejects
# "password", and the cache then fails to authenticate upstream.
#######################################

# Secrets Manager secret for Azure Container Registry credentials
# Required for ECR pull-through cache to authenticate with ACR
resource "aws_secretsmanager_secret" "acr_credentials" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  count = var.acr_registry_url != "" ? 1 : 0

  name        = "ecr-pullthroughcache/${var.acr_registry_url}"
  description = "Azure Container Registry credentials for ECR pull-through cache"
  kms_key_id  = local.infrastructure.kms_key_secrets_manager_arn

  tags = {
    Name = "${module.naming.id}-acr-credentials"
  }
}

# Secret value is populated by seed-secrets.sh (reads ACR credentials from 1Password)

# Docker Hub credentials for the pull-through cache. Docker Hub requires
# authentication, so the rule cannot be created until this holds a value.
resource "aws_secretsmanager_secret" "dockerhub_credentials" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  count = var.enable_dockerhub_pull_through ? 1 : 0

  name        = "ecr-pullthroughcache/docker.io"
  description = "Docker Hub credentials for ECR pull-through cache"
  kms_key_id  = local.infrastructure.kms_key_secrets_manager_arn

  tags = {
    Name = "${module.naming.id}-dockerhub-credentials"
  }
}

# Secret value is populated by seed-secrets.sh

resource "aws_secretsmanager_secret_policy" "dockerhub_credentials" {
  count = var.enable_dockerhub_pull_through ? 1 : 0

  secret_arn = aws_secretsmanager_secret.dockerhub_credentials[0].arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowECRPullThroughCache"
        Effect    = "Allow"
        Principal = { Service = "pullthroughcache.ecr.amazonaws.com" }
        Action    = "secretsmanager:GetSecretValue"
        Resource  = aws_secretsmanager_secret.dockerhub_credentials[0].arn
      }
    ]
  })
}

# Resource policy to allow ECR to access the secret
resource "aws_secretsmanager_secret_policy" "acr_credentials" {
  count = var.acr_registry_url != "" ? 1 : 0

  secret_arn = aws_secretsmanager_secret.acr_credentials[0].arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowECRPullThroughCache"
        Effect    = "Allow"
        Principal = { Service = "pullthroughcache.ecr.amazonaws.com" }
        Action    = "secretsmanager:GetSecretValue"
        Resource  = aws_secretsmanager_secret.acr_credentials[0].arn
      }
    ]
  })
}

# ECR Pull Through Cache Rules
# Exclude ACR-related rules if credentials are not configured to avoid update errors
locals {
  # Filter out ACR rules if credentials are not provided
  # AWS doesn't allow removing credentials from existing rules, so we skip them entirely
  # Use variable (known at plan time) instead of resource reference to avoid for_each unknown key errors
  acr_configured = var.acr_registry_url != ""
  # Filter registries: exclude ACR-related ones if ACR is not configured
  ecr_pull_through_cache_registries = local.acr_configured ? var.ecr_pull_through_cache_upstream_registries : [for reg in var.ecr_pull_through_cache_upstream_registries : reg if reg != var.acr_registry_url && reg != local.acr_alias]

  # The prefixes that actually get a rule below; one with no upstream URL is
  # dropped there, so a grant naming it would authorise nothing.
  ecr_pull_through_cache_prefixes = [
    for reg in local.ecr_pull_through_cache_registries :
    reg if contains(keys(local.ecr_pull_through_cache_upstream_urls), reg)
  ]

  # Every caller that may import on a cold cache is held to these. Account-wide,
  # a node could claim a repository name ECR has not issued and fill it itself.
  # ECR assumes a trailing "/" on a prefix and accepts one in the value, and the
  # reserved ROOT prefix caches at the registry root, with no prefix segment.
  ecr_pull_through_cache_repository_arns = [
    for prefix in local.ecr_pull_through_cache_prefixes :
    format(
      "arn:aws:ecr:%s:%s:repository/%s*",
      var.aws_region,
      data.aws_caller_identity.current.account_id,
      prefix == "ROOT" ? "" : "${trimsuffix(prefix, "/")}/",
    )
  ]
}

resource "aws_ecr_pull_through_cache_rule" "main" {
  for_each = toset(local.ecr_pull_through_cache_prefixes)

  ecr_repository_prefix = each.value
  upstream_registry_url = local.ecr_pull_through_cache_upstream_urls[each.value]

  # For authenticated registries (ACR), provide the credential ARN
  # Support both the full ACR URL and the short alias (extracted from ACR URL)
  credential_arn = (
    (each.value == var.acr_registry_url || each.value == local.acr_alias) && local.acr_configured
    ? aws_secretsmanager_secret.acr_credentials[0].arn
    : each.value == "docker.io" && var.enable_dockerhub_pull_through
    ? aws_secretsmanager_secret.dockerhub_credentials[0].arn
    : null
  )

  depends_on = [
    aws_secretsmanager_secret_policy.acr_credentials,
    aws_secretsmanager_secret_policy.dockerhub_credentials,
  ]
}

# Guard against silently-dropped cache rules.
#
# The for_each above keeps only registries that are keys of
# local.ecr_pull_through_cache_upstream_urls; anything else is discarded with no
# error at plan or apply time. The usual cause is an ACR entry in
# ecr_pull_through_cache_upstream_registries that no longer matches
# acr_registry_url (or the alias derived from it) -- e.g. the environment tfvars
# were configured for a fork but the repository-root common.auto.tfvars still
# carries the template's example value. The symptom is an EKS cluster that
# cannot pull application images, long after apply reported success.
check "ecr_pull_through_cache_registries_resolvable" {
  assert {
    condition = length(setsubtract(
      toset(local.ecr_pull_through_cache_registries),
      toset(keys(local.ecr_pull_through_cache_upstream_urls))
    )) == 0
    error_message = format(
      "No upstream registry URL is known for pull-through cache prefix(es): %s. Add them to ecr_pull_through_cache_upstream_urls, or (for ACR) make sure they match acr_registry_url = %q and its alias %q.",
      join(", ", tolist(setsubtract(
        toset(local.ecr_pull_through_cache_registries),
        toset(keys(local.ecr_pull_through_cache_upstream_urls))
      ))),
      var.acr_registry_url,
      local.acr_alias
    )
  }
}
