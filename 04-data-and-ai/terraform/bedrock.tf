# Bedrock model invocation logging to CloudWatch Logs
# Model access is controlled at the organization level via SCPs

resource "aws_cloudwatch_log_group" "bedrock_logs" {
  name              = "${module.naming.log_group_prefix}/bedrock/model-invocations"
  retention_in_days = max(var.cloudwatch_log_retention_days, 365)
  kms_key_id        = local.infrastructure.kms_key_cloudwatch_logs_arn

  tags = {
    Name    = "log-${module.naming.id}-bedrock"
    Purpose = "bedrock-model-invocation-logs"
  }
}

data "aws_iam_policy_document" "bedrock_logging_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["bedrock.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:bedrock:${data.aws_region.current.id}:${data.aws_caller_identity.current.account_id}:*"]
    }
  }
}

resource "aws_iam_role" "bedrock_logging" {
  name = "role-${module.naming.id}-bedrock-logging"

  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.bedrock_logging_assume.json

  tags = {
    Name = "role-${module.naming.id}-bedrock-logging"
  }
}

data "aws_iam_policy_document" "bedrock_logging" {
  statement {
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["${aws_cloudwatch_log_group.bedrock_logs.arn}:log-stream:*"]
  }
}

resource "aws_iam_role_policy" "bedrock_logging" {
  name   = "policy-${module.naming.id}-bedrock-logging"
  role   = aws_iam_role.bedrock_logging.id
  policy = data.aws_iam_policy_document.bedrock_logging.json
}

resource "aws_bedrock_model_invocation_logging_configuration" "main" {
  logging_config {
    cloudwatch_config {
      log_group_name = aws_cloudwatch_log_group.bedrock_logs.name
      role_arn       = aws_iam_role.bedrock_logging.arn
    }

    # Metadata only: time, request id, caller, model or profile and token
    # counts are logged; prompts and answers are not. The provider has no
    # audio setting, and AWS includes that one only when it is set.
    text_data_delivery_enabled      = false
    image_data_delivery_enabled     = false
    embedding_data_delivery_enabled = false
    video_data_delivery_enabled     = false
  }

  depends_on = [
    aws_cloudwatch_log_group.bedrock_logs,
    aws_iam_role.bedrock_logging
  ]
}

locals {
  # Bedrock's cross-region profile prefixes follow the region's geography; others fall back to global.
  bedrock_geo_prefix = coalesce(var.bedrock_geo_prefix, lookup({ us = "us", eu = "eu", ap = "apac" }, split("-", var.aws_region)[0], "global"))

  bedrock_profile_sources = {
    for k, v in var.bedrock_inference_profiles : k => (
      v.source_type == "inference-profile" ? "${coalesce(v.geo, local.bedrock_geo_prefix)}.${v.model_id}" : v.model_id
    )
  }
}

# Application Inference Profiles
# Wrap system cross-region inference profiles for per-model cost tracking and CloudWatch metrics
# LiteLLM and workloads can invoke these via the account-scoped ARN
resource "aws_bedrock_inference_profile" "model" {
  for_each = var.bedrock_inference_profiles

  name = "${module.naming.id}-${each.key}"

  model_source {
    copy_from = "arn:aws:bedrock:${var.aws_region}::${each.value.source_type}/${local.bedrock_profile_sources[each.key]}"
  }

  tags = {
    Name  = "${module.naming.id}-${each.key}"
    Model = local.bedrock_profile_sources[each.key]
  }
}

data "aws_bedrock_foundation_models" "available" {
  by_provider = "Amazon"
}

# These were created behind a count, so their addresses carried an index.
# Terraform does detect that on its own for a single instance, and these say so
# anyway: the one address here that must not be rebuilt is a log group holding
# the record this configuration exists to keep, and that is worth stating
# rather than leaving to a behaviour nobody can see in the diff.
moved {
  from = aws_cloudwatch_log_group.bedrock_logs[0]
  to   = aws_cloudwatch_log_group.bedrock_logs
}

moved {
  from = aws_iam_role.bedrock_logging[0]
  to   = aws_iam_role.bedrock_logging
}

moved {
  from = aws_iam_role_policy.bedrock_logging[0]
  to   = aws_iam_role_policy.bedrock_logging
}

moved {
  from = aws_bedrock_model_invocation_logging_configuration.main[0]
  to   = aws_bedrock_model_invocation_logging_configuration.main
}
