data "aws_iam_policy_document" "github_actions_terraform_state" {
  count = var.use_oidc && var.github_repository != "" ? 1 : 0

  statement {
    sid    = "S3StateAccess"
    effect = "Allow"

    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:ListBucket",
      "s3:DeleteObject",
      # Read-only bucket-config attributes that aws_s3_bucket reads during
      # refresh. Without these, plan/apply fails with 403 before reaching
      # any code path that could fix this same policy. Note IAM action names
      # don't always match the S3 API call names (e.g. API GetBucketReplication
      # is IAM s3:GetReplicationConfiguration).
      "s3:GetBucketCORS",
      "s3:GetBucketLogging",
      "s3:GetBucketWebsite",
      "s3:GetReplicationConfiguration",
      "s3:GetBucketObjectLockConfiguration",
      "s3:GetAccelerateConfiguration",
      "s3:GetBucketRequestPayment",
      "s3:GetBucketPolicyStatus",
    ]

    # Both buckets are managed by this layer; access_logs is the destination
    # for terraform_state's access logging, so the role needs the same reads
    # on it during refresh.
    resources = [
      aws_s3_bucket.terraform_state.arn,
      "${aws_s3_bucket.terraform_state.arn}/*",
      aws_s3_bucket.access_logs.arn,
      "${aws_s3_bucket.access_logs.arn}/*",
    ]
  }

  dynamic "statement" {
    for_each = var.enable_server_side_encryption ? [1] : []
    content {
      sid    = "KMSStateEncryption"
      effect = "Allow"

      actions = [
        "kms:Decrypt",
        "kms:GenerateDataKey",
        "kms:DescribeKey",
      ]

      resources = [
        aws_kms_key.terraform_state[0].arn,
      ]
    }
  }
}

resource "aws_iam_role_policy" "github_actions_terraform" {
  count = var.use_oidc && var.github_repository != "" ? 1 : 0

  name = "${module.naming.iam_role_prefix}-terraform-state-access"
  role = aws_iam_role.github_actions[0].id

  policy = data.aws_iam_policy_document.github_actions_terraform_state[0].json
}

# Chunked into managed policies: one caps at 6,144 characters and a role's
# inline policies share 10,240, which the full set is past. Resources stay "*"
# because these roles create what they then manage. Derivation: see docs/security-baseline.md.
data "aws_iam_policy_document" "pipeline_read" {
  #checkov:skip=CKV_AWS_107: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_108: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_109: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_110: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_111: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  count = var.use_oidc && var.github_repository != "" ? length(local.pipeline_read_chunks) : 0

  statement {
    sid       = "AllowPipelineReads"
    effect    = "Allow"
    actions   = local.pipeline_read_chunks[count.index]
    resources = ["*"]
  }
}

data "aws_iam_policy_document" "pipeline_write" {
  #checkov:skip=CKV_AWS_107: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_108: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_109: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_110: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_111: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  count = var.use_oidc && var.github_repository != "" ? length(local.pipeline_write_chunks) : 0

  statement {
    sid       = "AllowPipelineWrites"
    effect    = "Allow"
    actions   = local.pipeline_write_chunks[count.index]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "pipeline_read" {
  count  = var.use_oidc && var.github_repository != "" ? length(local.pipeline_read_chunks) : 0
  name   = "${module.naming.iam_role_prefix}-pipeline-read-${count.index}"
  policy = data.aws_iam_policy_document.pipeline_read[count.index].json
  tags   = local.tags
}

resource "aws_iam_policy" "pipeline_write" {
  count  = var.use_oidc && var.github_repository != "" ? length(local.pipeline_write_chunks) : 0
  name   = "${module.naming.iam_role_prefix}-pipeline-write-${count.index}"
  policy = data.aws_iam_policy_document.pipeline_write[count.index].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "deploy_read" {
  count      = var.use_oidc && var.github_repository != "" ? length(local.pipeline_read_chunks) : 0
  role       = aws_iam_role.github_actions[0].name
  policy_arn = aws_iam_policy.pipeline_read[count.index].arn
}

resource "aws_iam_role_policy_attachment" "deploy_write" {
  count      = var.use_oidc && var.github_repository != "" ? length(local.pipeline_write_chunks) : 0
  role       = aws_iam_role.github_actions[0].name
  policy_arn = aws_iam_policy.pipeline_write[count.index].arn
}

# The plan role gets the reads and is simply not granted the writes; an explicit
# Deny would also catch the state access it needs. Reads it holds: see docs/security-baseline.md.
resource "aws_iam_role_policy_attachment" "plan_read" {
  count      = var.use_oidc && var.github_repository != "" ? length(local.pipeline_read_chunks) : 0
  role       = aws_iam_role.github_actions_plan[0].name
  policy_arn = aws_iam_policy.pipeline_read[count.index].arn
}

# Small enough to stay inline on both roles.
data "aws_iam_policy_document" "github_actions_guardrails" {
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  count = var.use_oidc && var.github_repository != "" ? 1 : 0

  statement {
    sid       = "AllowReadOnly"
    effect    = "Allow"
    actions   = ["sts:GetCallerIdentity", "organizations:DescribeOrganization"]
    resources = ["*"]
  }

  statement {
    sid    = "DenyDangerousActions"
    effect = "Deny"
    actions = [
      "iam:CreateLoginProfile", "iam:CreateAccessKey", "iam:UpdateLoginProfile",
      "iam:AttachUserPolicy", "iam:CreateGroup", "iam:DeleteGroup", "iam:AttachGroupPolicy",
      "organizations:*", "account:*",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "github_actions_guardrails" {
  count  = var.use_oidc && var.github_repository != "" ? 1 : 0
  name   = "${module.naming.iam_role_prefix}-github-actions-guardrails"
  role   = aws_iam_role.github_actions[0].id
  policy = data.aws_iam_policy_document.github_actions_guardrails[0].json
}

resource "aws_iam_role_policy" "github_actions_plan_guardrails" {
  count  = var.use_oidc && var.github_repository != "" ? 1 : 0
  name   = "${module.naming.iam_role_prefix}-github-actions-plan-guardrails"
  role   = aws_iam_role.github_actions_plan[0].id
  policy = data.aws_iam_policy_document.github_actions_guardrails[0].json
}

resource "aws_iam_role_policy" "github_actions_plan_terraform" {
  count  = var.use_oidc && var.github_repository != "" ? 1 : 0
  name   = "${module.naming.iam_role_prefix}-plan-terraform-state-access"
  role   = aws_iam_role.github_actions_plan[0].id
  policy = data.aws_iam_policy_document.github_actions_terraform_state[0].json
}
