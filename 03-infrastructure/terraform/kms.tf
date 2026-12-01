# General Encryption Key
# Used for: EKS secrets, EBS volumes, S3, RDS, ElastiCache, ECR
resource "aws_kms_key" "general" {
  description = "KMS key for general encryption (EKS, EBS, S3, RDS, ElastiCache, ECR)"
  # AWS requires minimum 7 days - enforce when 0 is specified (for fast teardown in dev/sbx)
  deletion_window_in_days = var.kms_deletion_window == 0 ? 7 : var.kms_deletion_window
  enable_key_rotation     = var.kms_enable_rotation

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow CloudWatch Logs"
        Effect = "Allow"
        Principal = {
          Service = "logs.${var.aws_region}.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
        Condition = {
          ArnEquals = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*"
          }
        }
      },
      {
        Sid    = "Allow EKS"
        Effect = "Allow"
        Principal = {
          Service = "eks.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow EC2 and Auto Scaling direct key usage"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling"
          Service = [
            "ec2.amazonaws.com",
            "autoscaling.amazonaws.com"
          ]
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow EC2 and Auto Scaling grant creation"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling"
          Service = [
            "ec2.amazonaws.com",
            "autoscaling.amazonaws.com"
          ]
        }
        Action = [
          "kms:CreateGrant"
        ]
        Resource = "*"
        Condition = {
          Bool = { "kms:GrantIsForAWSResource" = "true" }
        }
      },
      {
        Sid    = "Allow RDS direct key usage"
        Effect = "Allow"
        Principal = {
          Service = "rds.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow RDS grant creation"
        Effect = "Allow"
        Principal = {
          Service = "rds.amazonaws.com"
        }
        Action = [
          "kms:CreateGrant"
        ]
        Resource = "*"
        Condition = {
          Bool = { "kms:GrantIsForAWSResource" = "true" }
        }
      },
      {
        Sid    = "Allow ElastiCache"
        Effect = "Allow"
        Principal = {
          Service = "elasticache.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow S3"
        Effect = "Allow"
        Principal = {
          Service = "s3.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow ECR"
        Effect = "Allow"
        Principal = {
          Service = "ecr.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow SNS"
        Effect = "Allow"
        Principal = {
          Service = "sns.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        # Without this an alarm transitions, fails to publish, and says so only
        # in its own history: "does not have authorization to access the SNS
        # topic encryption key".
        Sid    = "Allow CloudWatch alarms to publish to the encrypted alerts topic"
        Effect = "Allow"
        Principal = {
          Service = "cloudwatch.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey*"
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
          ArnLike = {
            "aws:SourceArn" = "arn:aws:cloudwatch:${var.aws_region}:${data.aws_caller_identity.current.account_id}:alarm:*"
          }
        }
      },
      {
        # The topic is encrypted, so a rule publishing to it needs the key.
        # No condition: AWS does not support aws:SourceAccount, aws:SourceArn or
        # aws:SourceOrgID here for EventBridge to an encrypted topic, and one
        # would stop the delivery rather than narrow it. The topic policy
        # carries the account restriction instead.
        Sid    = "Allow EventBridge rules to publish to the encrypted alerts topic"
        Effect = "Allow"
        Principal = {
          Service = "events.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey*"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow EFS"
        Effect = "Allow"
        Principal = {
          Service = "elasticfilesystem.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name    = "kms-${module.naming.id}-general"
    Purpose = "general-encryption"
  }
}

resource "aws_kms_alias" "general" {
  name          = "alias/kms-${module.naming.id}-general"
  target_key_id = aws_kms_key.general.key_id
}

# Secrets Manager Encryption Key
# Used for: Secrets Manager secrets encryption
resource "aws_kms_key" "secrets_manager" {
  description = "KMS key for Secrets Manager encryption"
  # AWS requires minimum 7 days - enforce when 0 is specified (for fast teardown in dev/sbx)
  deletion_window_in_days = var.kms_deletion_window == 0 ? 7 : var.kms_deletion_window
  enable_key_rotation     = var.kms_enable_rotation

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow Secrets Manager"
        Effect = "Allow"
        Principal = {
          Service = "secretsmanager.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "Allow ECR Pull Through Cache"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aws-service-role/pullthroughcache.ecr.amazonaws.com/AWSServiceRoleForECRPullThroughCache"
        }
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey",
          "kms:GenerateDataKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name    = "kms-${module.naming.id}-secrets-manager"
    Purpose = "secrets-manager"
  }
}

resource "aws_kms_alias" "secrets_manager" {
  name          = "alias/kms-${module.naming.id}-secrets-manager"
  target_key_id = aws_kms_key.secrets_manager.key_id
}

# CloudWatch Logs Encryption Key
# Used for: CloudWatch Log Groups encryption
resource "aws_kms_key" "cloudwatch_logs" {
  description = "KMS key for CloudWatch Logs encryption"
  # AWS requires minimum 7 days - enforce when 0 is specified (for fast teardown in dev/sbx)
  deletion_window_in_days = var.kms_deletion_window == 0 ? 7 : var.kms_deletion_window
  enable_key_rotation     = var.kms_enable_rotation

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow CloudWatch Logs"
        Effect = "Allow"
        Principal = {
          Service = "logs.${var.aws_region}.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
        Condition = {
          ArnEquals = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*"
          }
        }
      }
    ]
  })

  tags = {
    Name    = "kms-${module.naming.id}-cloudwatch-logs"
    Purpose = "cloudwatch-logs"
  }
}

resource "aws_kms_alias" "cloudwatch_logs" {
  name          = "alias/kms-${module.naming.id}-cloudwatch-logs"
  target_key_id = aws_kms_key.cloudwatch_logs.key_id
}

# Managed Prometheus Encryption Key
# Used for: Managed Prometheus workspace encryption
resource "aws_kms_key" "prometheus" {
  count = var.enable_managed_prometheus ? 1 : 0

  description = "KMS key for Managed Prometheus workspace encryption"
  # AWS requires minimum 7 days - enforce when 0 is specified (for fast teardown in dev/sbx)
  deletion_window_in_days = var.kms_deletion_window == 0 ? 7 : var.kms_deletion_window
  enable_key_rotation     = var.kms_enable_rotation

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "Allow Prometheus Service"
        Effect = "Allow"
        Principal = {
          Service = "aps.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name    = "kms-${module.naming.id}-prometheus"
    Purpose = "prometheus"
  }
}

resource "aws_kms_alias" "prometheus" {
  count         = var.enable_managed_prometheus ? 1 : 0
  name          = "alias/kms-${module.naming.id}-prometheus"
  target_key_id = aws_kms_key.prometheus[0].key_id
}

resource "aws_kms_key" "events" {
  description = "KMS key for EventBridge deliveries to SQS (Karpenter interruption)"
  # AWS requires minimum 7 days - enforce when 0 is specified (for fast teardown in dev/sbx)
  deletion_window_in_days = var.kms_deletion_window == 0 ? 7 : var.kms_deletion_window
  enable_key_rotation     = var.kms_enable_rotation

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        # The three actions EventBridge documents for a customer managed key.
        # Without them a delivery to an encrypted queue fails silently.
        #
        # aws:SourceArn carries the *rule* ARN on this call, not the queue's.
        # Demonstrated on an isolated key: a matching pattern delivered in ten
        # seconds, a deliberately non-matching one delivered nothing and left
        # one FailedInvocation.
        Sid    = "Allow EventBridge to use the key"
        Effect = "Allow"
        Principal = {
          Service = "events.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey"
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "aws:SourceArn" = "arn:aws:events:${var.aws_region}:${data.aws_caller_identity.current.account_id}:rule/${module.naming.id}-karpenter-*"
          }
        }
      }
    ]
  })

  tags = {
    Name    = "kms-${module.naming.id}-events"
    Purpose = "events"
  }
}

resource "aws_kms_alias" "events" {
  name          = "alias/kms-${module.naming.id}-events"
  target_key_id = aws_kms_key.events.key_id
}

# EBS Encryption by Default
# Ensures all new EBS volumes are encrypted automatically
resource "aws_ebs_encryption_by_default" "main" {
  enabled = true
}

resource "aws_ebs_default_kms_key" "main" {
  key_arn = aws_kms_key.general.arn
}

# A Region is configured one at a time, and a volume restored into the
# recovery Region would otherwise be created unencrypted — the setting here
# says nothing about anywhere else.
#
# Only where a pair exists: unpaired, aws.recovery aliases the home Region,
# and a second owner of that one setting disables it when either is removed.
#
# The key is the Region's AWS-managed one, because this account has no
# customer managed key there; a volume is encrypted either way, and giving the
# recovery Region its own key is a larger change than this.
resource "aws_ebs_encryption_by_default" "recovery" {
  count = local.recovery_region != null ? 1 : 0

  provider = aws.recovery
  enabled  = true
}

moved {
  from = aws_ebs_encryption_by_default.recovery
  to   = aws_ebs_encryption_by_default.recovery[0]
}
