resource "aws_security_group" "github_runners" {
  #checkov:skip=CKV2_AWS_5: see docs/security-baseline.md
  count = var.enable_github_runners ? 1 : 0

  name        = "${module.naming.id}-github-runners"
  description = "Security group for GitHub Actions self-hosted runners"
  vpc_id      = aws_vpc.main.id

  tags = {
    Name = "${module.naming.id}-github-runners-sg"
  }
}

# Outbound to internet (for GitHub API, package registries)
resource "aws_vpc_security_group_egress_rule" "github_runners_https_internet" {
  count = var.enable_github_runners ? 1 : 0

  security_group_id = aws_security_group.github_runners[0].id
  description       = "HTTPS outbound for GitHub API and registries"
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
  cidr_ipv4         = "0.0.0.0/0"
}

# Outbound to VPC endpoints
resource "aws_vpc_security_group_egress_rule" "github_runners_https_vpc" {
  count = var.enable_github_runners ? 1 : 0

  security_group_id = aws_security_group.github_runners[0].id
  description       = "HTTPS to VPC endpoints"
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
  cidr_ipv4         = aws_vpc.main.cidr_block
}

resource "aws_subnet" "github_runners" {
  count = var.enable_github_runners ? length(local.availability_zones) : 0

  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(var.vpc_cidr, local.subnet_allocations.runners.newbits, local.subnet_allocations.runners.start + count.index) # /26 subnets, non-overlapping
  availability_zone = local.availability_zones[count.index]

  tags = {
    Name = "${module.naming.id}-github-runners-${local.availability_zones[count.index]}"
    Type = "github-runners"
  }
}

resource "aws_route_table_association" "github_runners" {
  count = var.enable_github_runners && var.enable_nat_gateway ? length(aws_subnet.github_runners) : 0

  subnet_id      = aws_subnet.github_runners[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

resource "aws_iam_role" "github_runners" {
  count = var.enable_github_runners ? 1 : 0

  name = "${module.naming.id}-github-runners"

  permissions_boundary = local.permissions_boundary

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "codebuild.amazonaws.com"
        }
        Action = "sts:AssumeRole"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
            # Built from the project name, not the project resource, which
            # takes this role as an input.
            "aws:SourceArn" = "arn:aws:codebuild:${data.aws_region.current.id}:${data.aws_caller_identity.current.account_id}:project/${module.naming.id}-github-runners"
          }
        }
      }
    ]
  })

}

resource "aws_iam_role_policy" "github_runners" {
  #checkov:skip=CKV_AWS_290: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_355: see docs/security-baseline.md
  count = var.enable_github_runners ? 1 : 0

  name = "github-runners-policy"
  role = aws_iam_role.github_runners[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*"
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterface",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DeleteNetworkInterface",
          "ec2:DescribeSubnets",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeDhcpOptions",
          "ec2:DescribeVpcs"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterfacePermission"
        ]
        Resource = "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:network-interface/*"
        Condition = {
          StringEquals = {
            "ec2:Subnet" = [for subnet in aws_subnet.github_runners : subnet.arn]
          }
        }
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:GetAuthorizationToken",
          "ecr:BatchCheckLayerAvailability",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage"
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:GetSecretValue"
        ]
        Resource = "arn:aws:secretsmanager:${var.aws_region}:${data.aws_caller_identity.current.account_id}:secret:github-*"
      }
    ]
  })
}

resource "aws_cloudwatch_log_group" "github_runners" {
  count = var.enable_github_runners ? 1 : 0

  name              = "${module.naming.log_group_prefix}/github-runners"
  retention_in_days = var.environment == "sbx" ? var.cloudwatch_log_retention_days : max(var.cloudwatch_log_retention_days, 365)
  kms_key_id        = aws_kms_key.cloudwatch_logs.arn

  tags = {
    Name    = "log-${module.naming.id}-github-runners"
    Purpose = "github-runner-build-logs"
  }
}

resource "aws_codebuild_project" "github_runners" {
  count        = var.enable_github_runners ? 1 : 0
  name         = "${module.naming.id}-github-runners"
  service_role = aws_iam_role.github_runners[0].arn

  artifacts { type = "NO_ARTIFACTS" }
  environment {
    compute_type    = "BUILD_GENERAL1_SMALL"
    image           = "aws/codebuild/amazonlinux2-x86_64-standard:5.0"
    type            = "LINUX_CONTAINER"
    privileged_mode = false
  }
  source {
    type      = "NO_SOURCE"
    buildspec = "version: 0.2\nphases:\n  build:\n    commands:\n      - echo managed-by-github-actions"
  }
  vpc_config {
    vpc_id             = aws_vpc.main.id
    subnets            = aws_subnet.github_runners[*].id
    security_group_ids = [aws_security_group.github_runners[0].id]
  }
  # Without this the project has no logging configuration at all.
  logs_config {
    cloudwatch_logs {
      status     = "ENABLED"
      group_name = aws_cloudwatch_log_group.github_runners[0].name
    }
    s3_logs {
      status = "DISABLED"
    }
  }

  tags = { Name = "${module.naming.id}-github-runners" }
}
