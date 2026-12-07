#######################################
# EKS Pod Identity
#######################################
#
# IAM roles for EKS workloads using Pod Identity.
# These roles can be used by Kubernetes pods to access AWS services.
#
# Note: External Secrets Operator (ESO) role is managed by platform workloads.
#######################################

# Shared assume role policy for all Pod Identity roles
data "aws_iam_policy_document" "pod_identity_assume" {
  statement {
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
    actions = ["sts:AssumeRole", "sts:TagSession"]
  }
}

#######################################
# EBS CSI Driver Role
#######################################
# Required for the EBS CSI driver addon to provision EBS volumes

resource "aws_iam_role" "ebs_csi" {
  name                 = "${module.naming.id}-ebs-csi-driver"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-ebs-csi-driver"
  }
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

data "aws_iam_policy_document" "ebs_csi_kms" {
  statement {
    sid    = "KMSForEBSEncryption"
    effect = "Allow"
    actions = [
      "kms:CreateGrant",
      "kms:ListGrants",
      "kms:RevokeGrant",
    ]
    resources = [local.infrastructure.kms_key_arn]
    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
  }
  statement {
    sid    = "KMSEncryptDecrypt"
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncryptFrom",
      "kms:ReEncryptTo",
      "kms:GenerateDataKey",
      "kms:GenerateDataKeyWithoutPlaintext",
      "kms:DescribeKey",
    ]
    resources = [local.infrastructure.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "ebs_csi_kms" {
  name   = "ebs-kms-encryption"
  role   = aws_iam_role.ebs_csi.id
  policy = data.aws_iam_policy_document.ebs_csi_kms.json
}

resource "aws_eks_pod_identity_association" "ebs_csi" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
  role_arn        = aws_iam_role.ebs_csi.arn
}

#######################################
# EFS CSI Driver Role
#######################################
# Required for the EFS CSI driver addon to mount EFS volumes

resource "aws_iam_role" "efs_csi" {
  name                 = "${module.naming.id}-efs-csi-driver"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-efs-csi-driver"
  }
}

resource "aws_iam_role_policy_attachment" "efs_csi" {
  role       = aws_iam_role.efs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEFSCSIDriverPolicy"
}

resource "aws_eks_pod_identity_association" "efs_csi" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "efs-csi-controller-sa"
  role_arn        = aws_iam_role.efs_csi.arn
}

#######################################
# Cluster Secrets Role
#######################################
# Used by ClusterSecretStore service account in unique namespace

resource "aws_iam_role" "cluster_secrets" {
  name                 = "${module.naming.id}-cluster-secrets"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-cluster-secrets"
  }
}

data "aws_iam_policy_document" "cluster_secrets" {
  statement {
    sid    = "SecretsManagerAccess"
    effect = "Allow"
    actions = [
      "secretsmanager:GetSecretValue",
      "secretsmanager:DescribeSecret",
    ]
    resources = ["arn:aws:secretsmanager:${var.aws_region}:${data.aws_caller_identity.current.account_id}:secret:*"]

    # CA 7.6 limits this role to the installation's own secrets. The names share
    # no prefix, so the tag Terraform puts on every one of them is the scope.
    condition {
      test     = "StringEquals"
      variable = "secretsmanager:ResourceTag/product:Environment"
      values   = [var.environment]
    }
  }

  # The deploy pipeline's credential store opens the vault the other external
  # values come from, so the tag scope above must not be what decides it.
  statement {
    sid       = "DenyCredentialStore"
    effect    = "Deny"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = ["arn:aws:secretsmanager:${var.aws_region}:${data.aws_caller_identity.current.account_id}:secret:ci-credential-store-*"]
  }

  statement {
    sid       = "KMSDecrypt"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [local.infrastructure.kms_key_secrets_manager_arn]
  }

  # A peer-pod guest pulls its own image and cannot reach an instance profile,
  # so ESO mints the registry token the guest's auth.json carries.
  statement {
    #checkov:skip=CKV_AWS_356: GetAuthorizationToken is registry-wide and takes no resource ARN
    sid       = "ECRAuthorizationToken"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # The minted token carries this role's identity, so a cold cache imports under
  # it. No configured prefix means no statement: an empty Resource is malformed.
  dynamic "statement" {
    for_each = length(local.ecr_pull_through_cache_repository_arns) > 0 ? [1] : []

    content {
      sid    = "ECRPullSandboxImages"
      effect = "Allow"
      actions = [
        "ecr:BatchCheckLayerAvailability",
        "ecr:BatchGetImage",
        "ecr:GetDownloadUrlForLayer",
        "ecr:BatchImportUpstreamImage",
        "ecr:CreateRepository",
      ]
      resources = local.ecr_pull_through_cache_repository_arns
    }
  }

  # ArgoCD's repo-server pulls the mirrored chart with the same token, and
  # `mirror` is populated by hand rather than by a pull-through rule.
  statement {
    sid    = "ECRReadMirroredArtifacts"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = ["arn:aws:ecr:${var.aws_region}:${data.aws_caller_identity.current.account_id}:repository/mirror/*"]
  }
}

resource "aws_iam_role_policy" "cluster_secrets" {
  name   = "secrets-manager-access"
  role   = aws_iam_role.cluster_secrets.id
  policy = data.aws_iam_policy_document.cluster_secrets.json
}

resource "aws_eks_pod_identity_association" "cluster_secrets" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "external-secrets"
  role_arn        = aws_iam_role.cluster_secrets.arn
}

#######################################
# Cert-Manager Route 53 Role
#######################################
# Used by cert-manager service account for Route 53 DNS-01 validation
# Allows cert-manager to create/delete DNS records for Let's Encrypt validation

resource "aws_iam_role" "cert_manager_route53" {
  name                 = "${module.naming.id}-cert-manager-route53"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-cert-manager-route53"
  }
}

data "aws_iam_policy_document" "cert_manager_route53" {
  #checkov:skip=CKV_AWS_355: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  statement {
    effect = "Allow"
    actions = [
      "route53:GetChange",
      "route53:ChangeResourceRecordSets",
      "route53:ListResourceRecordSets",
    ]
    resources = [
      "arn:aws:route53:::hostedzone/*",
      "arn:aws:route53:::change/*",
    ]
  }

  statement {
    effect = "Allow"
    actions = [
      "route53:ListHostedZones",
      "route53:ListHostedZonesByName",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "cert_manager_route53" {
  #checkov:skip=CKV_AWS_355: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  name   = "route53-dns01-validation"
  role   = aws_iam_role.cert_manager_route53.id
  policy = data.aws_iam_policy_document.cert_manager_route53.json
}

resource "aws_eks_pod_identity_association" "cert_manager" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "cert-manager"
  role_arn        = aws_iam_role.cert_manager_route53.arn
}

#######################################
# Assistants Core Role
#######################################
# Used by assistants-core service for Bedrock and S3 access

resource "aws_iam_role" "assistants_core" {
  name                 = "${module.naming.id}-assistants-core"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-assistants-core"
  }
}

data "aws_iam_policy_document" "assistants_core" {
  statement {
    effect = "Allow"
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = [
      # Region-wildcarded: a cross-region profile authorizes against the foundation
      # model in each region it may route to, not just the deployment region.
      "arn:aws:bedrock:*::foundation-model/*",
      "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:inference-profile/*",
    ]
  }

  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::*-ai-data"]
  }

  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = ["arn:aws:s3:::*-ai-data/*"]
  }
}

resource "aws_iam_role_policy" "assistants_core" {
  # Same grant shape as ingestion_worker, which uses this name too;
  # an inline policy name is scoped to its role.
  name   = "bedrock-s3-access"
  role   = aws_iam_role.assistants_core.id
  policy = data.aws_iam_policy_document.assistants_core.json

  # The name forces replacement; without this the old policy is deleted
  # first and the role briefly grants nothing.
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_eks_pod_identity_association" "assistants_core" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "assistants-core"
  role_arn        = aws_iam_role.assistants_core.arn
}

#######################################
# LiteLLM Role
#######################################
# Used by LiteLLM proxy for Bedrock model invocation

resource "aws_iam_role" "litellm" {
  name                 = "${module.naming.id}-litellm"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-litellm"
  }
}

data "aws_iam_policy_document" "litellm" {
  statement {
    effect = "Allow"
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = [
      "arn:aws:bedrock:*::foundation-model/*",
      "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:inference-profile/*",
      "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:application-inference-profile/*",
    ]
  }

}

resource "aws_iam_role_policy" "litellm" {
  name   = "litellm-model-access"
  role   = aws_iam_role.litellm.id
  policy = data.aws_iam_policy_document.litellm.json
}

resource "aws_eks_pod_identity_association" "litellm" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "litellm"
  role_arn        = aws_iam_role.litellm.arn
}

#######################################
# Chat Role
#######################################
# S3 and KMS access for the chat service.

resource "aws_iam_role" "chat" {
  name                 = "${module.naming.id}-chat"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-chat"
  }
}

data "aws_iam_policy_document" "chat" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = local.service_data_buckets
  }

  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:GetObjectVersion",
      "s3:DeleteObjectVersion",
    ]
    resources = local.service_data_bucket_objects
  }

  statement {
    # Both buckets are SSE-KMS on the general key, so object access needs it.
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = [local.infrastructure.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "chat" {
  name   = "s3-access"
  role   = aws_iam_role.chat.id
  policy = data.aws_iam_policy_document.chat.json
}

resource "aws_eks_pod_identity_association" "chat" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "backend-service-chat"
  role_arn        = aws_iam_role.chat.arn
}

#######################################
# Ingestion Role
#######################################
# Used by ingestion service for S3 access

resource "aws_iam_role" "ingestion" {
  name                 = "${module.naming.id}-ingestion"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-ingestion"
  }
}

data "aws_iam_policy_document" "ingestion" {
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = local.service_data_buckets
  }

  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:GetObjectVersion",
      "s3:DeleteObjectVersion",
    ]
    resources = local.service_data_bucket_objects
  }

  statement {
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = [local.infrastructure.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "ingestion" {
  name   = "s3-access"
  role   = aws_iam_role.ingestion.id
  policy = data.aws_iam_policy_document.ingestion.json
}

resource "aws_eks_pod_identity_association" "ingestion" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "backend-service-ingestion"
  role_arn        = aws_iam_role.ingestion.arn
}

#######################################
# Ingestion Worker Role
#######################################
# Used by ingestion-worker service for Bedrock and S3 access

resource "aws_iam_role" "ingestion_worker" {
  name                 = "${module.naming.id}-ingestion-worker"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-ingestion-worker"
  }
}

data "aws_iam_policy_document" "ingestion_worker" {
  statement {
    effect = "Allow"
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = [
      "arn:aws:bedrock:*::foundation-model/*",
      "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:inference-profile/*",
    ]
  }

  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = local.service_data_buckets
  }

  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:GetObjectVersion",
      "s3:DeleteObjectVersion",
    ]
    resources = local.service_data_bucket_objects
  }

  statement {
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = [local.infrastructure.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "ingestion_worker" {
  name   = "bedrock-s3-access"
  role   = aws_iam_role.ingestion_worker.id
  policy = data.aws_iam_policy_document.ingestion_worker.json
}

resource "aws_eks_pod_identity_association" "ingestion_worker" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "backend-service-ingestion-worker"
  role_arn        = aws_iam_role.ingestion_worker.arn
}

#######################################
# Speech Role
#######################################
# Used by speech service for AWS Transcribe access

resource "aws_iam_role" "speech" {
  name                 = "${module.naming.id}-speech"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-speech"
  }
}

data "aws_iam_policy_document" "speech" {
  #checkov:skip=CKV_AWS_111: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_290: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_355: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md

  # These actions do not support resource-level constraints (AWS IAM service authorization reference)
  statement {
    effect = "Allow"
    actions = [
      "transcribe:StartStreamTranscription",
      "transcribe:StartStreamTranscriptionWebSocket",
      "transcribe:StartTranscriptionJob",
      "transcribe:ListTranscriptionJobs",
    ]
    resources = ["*"]
  }

  # These actions support resource-level constraints — scoped to transcription jobs
  statement {
    effect = "Allow"
    actions = [
      "transcribe:GetTranscriptionJob",
      "transcribe:DeleteTranscriptionJob",
    ]
    resources = ["arn:aws:transcribe:${var.aws_region}:${data.aws_caller_identity.current.account_id}:transcription-job/*"]
  }
}

resource "aws_iam_role_policy" "speech" {
  #checkov:skip=CKV_AWS_111: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_290: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_355: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  name   = "transcribe-access"
  role   = aws_iam_role.speech.id
  policy = data.aws_iam_policy_document.speech.json
}

resource "aws_eks_pod_identity_association" "speech" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "backend-service-speech"
  role_arn        = aws_iam_role.speech.arn
}

#######################################
# AWS Load Balancer Controller Role
#######################################
# Used by AWS Load Balancer Controller for managing ALBs/NLBs
# and registering pod IPs into target groups via TargetGroupBinding

resource "aws_iam_role" "aws_lb_controller" {
  name                 = "${module.naming.id}-aws-lb-controller"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-aws-lb-controller"
  }
}

data "aws_iam_policy_document" "aws_lb_controller" {
  #checkov:skip=CKV_AWS_111: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_290: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_355: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  statement {
    effect = "Allow"
    actions = [
      "ec2:DescribeAccountAttributes",
      "ec2:DescribeAddresses",
      "ec2:DescribeAvailabilityZones",
      "ec2:DescribeInternetGateways",
      "ec2:DescribeVpcs",
      "ec2:DescribeVpcPeeringConnections",
      "ec2:DescribeSubnets",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeInstances",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeTags",
      "ec2:DescribeCoipPools",
      "ec2:GetCoipPoolUsage",
      "ec2:GetSecurityGroupsForVpc",
      "ec2:CreateTags",
      "ec2:DeleteTags",
      "ec2:AuthorizeSecurityGroupIngress",
      "ec2:RevokeSecurityGroupIngress",
      "ec2:CreateSecurityGroup",
      "ec2:DeleteSecurityGroup",
    ]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeLoadBalancerAttributes",
      "elasticloadbalancing:DescribeListeners",
      "elasticloadbalancing:DescribeListenerCertificates",
      "elasticloadbalancing:DescribeSSLPolicies",
      "elasticloadbalancing:DescribeRules",
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeTargetGroupAttributes",
      "elasticloadbalancing:DescribeTargetHealth",
      "elasticloadbalancing:DescribeTags",
      "elasticloadbalancing:DescribeTrustStores",
      "elasticloadbalancing:AddTags",
      "elasticloadbalancing:RemoveTags",
      "elasticloadbalancing:RegisterTargets",
      "elasticloadbalancing:DeregisterTargets",
      "elasticloadbalancing:SetWebAcl",
      "elasticloadbalancing:ModifyListener",
      "elasticloadbalancing:AddListenerCertificates",
      "elasticloadbalancing:RemoveListenerCertificates",
      "elasticloadbalancing:ModifyRule",
      "elasticloadbalancing:ModifyTargetGroup",
      "elasticloadbalancing:ModifyTargetGroupAttributes",
      "elasticloadbalancing:ModifyLoadBalancerAttributes",
      "elasticloadbalancing:SetIpAddressType",
      "elasticloadbalancing:SetSecurityGroups",
      "elasticloadbalancing:SetSubnets",
      "elasticloadbalancing:CreateLoadBalancer",
      "elasticloadbalancing:CreateTargetGroup",
      "elasticloadbalancing:CreateListener",
      "elasticloadbalancing:DeleteListener",
      "elasticloadbalancing:CreateRule",
      "elasticloadbalancing:DeleteRule",
      "elasticloadbalancing:DeleteTargetGroup",
      "elasticloadbalancing:DeleteLoadBalancer",
    ]
    resources = ["*"]
  }

  statement {
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["elasticloadbalancing.amazonaws.com"]
    }
  }

  statement {
    effect    = "Allow"
    actions   = ["cognito-idp:DescribeUserPoolClient"]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "acm:ListCertificates",
      "acm:DescribeCertificate",
      "acm:GetCertificate",
    ]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "wafv2:GetWebACL",
      "wafv2:GetWebACLForResource",
      "wafv2:AssociateWebACL",
      "wafv2:DisassociateWebACL",
    ]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "shield:GetSubscriptionState",
      "shield:DescribeProtection",
      "shield:CreateProtection",
      "shield:DeleteProtection",
    ]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "tag:GetResources",
      "tag:TagResources",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "aws_lb_controller" {
  #checkov:skip=CKV_AWS_111: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_290: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_355: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  name   = "aws-lb-controller"
  role   = aws_iam_role.aws_lb_controller.id
  policy = data.aws_iam_policy_document.aws_lb_controller.json
}

resource "aws_eks_pod_identity_association" "aws_lb_controller" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.aws_lb_controller.arn
}

#######################################
# Prometheus Role
#######################################
# Used by kube-prometheus-stack Prometheus for remote-write to AMP

resource "aws_iam_role" "prometheus" {
  count = local.data_and_ai.prometheus_workspace_arn != null ? 1 : 0

  name = "${module.naming.id}-prometheus"

  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-prometheus"
  }
}

data "aws_iam_policy_document" "prometheus" {
  count = local.data_and_ai.prometheus_workspace_arn != null ? 1 : 0

  statement {
    effect = "Allow"
    actions = [
      "aps:RemoteWrite",
      "aps:GetLabels",
      "aps:GetSeries",
      "aps:GetMetricMetadata",
    ]
    resources = [local.data_and_ai.prometheus_workspace_arn]
  }
}

resource "aws_iam_role_policy" "prometheus" {
  count = local.data_and_ai.prometheus_workspace_arn != null ? 1 : 0

  name   = "aps-remote-write"
  role   = aws_iam_role.prometheus[0].id
  policy = data.aws_iam_policy_document.prometheus[0].json
}

resource "aws_eks_pod_identity_association" "prometheus" {
  count = local.data_and_ai.prometheus_workspace_arn != null ? 1 : 0

  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "kube-prometheus-stack-prometheus"
  role_arn        = aws_iam_role.prometheus[0].arn
}

#######################################
# Grafana Pod Role
#######################################
# Used by self-hosted Grafana for querying AMP and CloudWatch

resource "aws_iam_role" "grafana_pod" {
  count = local.data_and_ai.prometheus_workspace_arn != null ? 1 : 0

  name = "${module.naming.id}-grafana-pod"

  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-grafana-pod"
  }
}

data "aws_iam_policy_document" "grafana_pod" {
  count = local.data_and_ai.prometheus_workspace_arn != null ? 1 : 0

  statement {
    effect = "Allow"
    actions = [
      "aps:QueryMetrics",
      "aps:GetLabels",
      "aps:GetSeries",
      "aps:GetMetricMetadata",
    ]
    resources = [local.data_and_ai.prometheus_workspace_arn]
  }

  statement {
    effect = "Allow"
    actions = [
      "cloudwatch:DescribeAlarmsForMetric",
      "cloudwatch:ListMetrics",
      "cloudwatch:GetMetricStatistics",
      "cloudwatch:GetMetricData",
    ]
    resources = ["arn:aws:cloudwatch:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "logs:DescribeLogGroups",
      "logs:GetLogGroupFields",
      "logs:StartQuery",
      "logs:StopQuery",
      "logs:GetQueryResults",
      "logs:GetLogEvents",
    ]
    resources = ["arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:*"]
  }
}

resource "aws_iam_role_policy" "grafana_pod" {
  count = local.data_and_ai.prometheus_workspace_arn != null ? 1 : 0

  name   = "aps-cloudwatch-read"
  role   = aws_iam_role.grafana_pod[0].id
  policy = data.aws_iam_policy_document.grafana_pod[0].json
}

resource "aws_eks_pod_identity_association" "grafana_pod" {
  count = local.data_and_ai.prometheus_workspace_arn != null ? 1 : 0

  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "kube-prometheus-stack-grafana"
  role_arn        = aws_iam_role.grafana_pod[0].arn
}

#######################################
# Loki Role
#######################################
# Used by Loki for S3 log storage backend

resource "aws_iam_role" "loki" {
  count = local.data_and_ai.s3_bucket_observability_arn != null ? 1 : 0

  name = "${module.naming.id}-loki"

  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-loki"
  }
}

data "aws_iam_policy_document" "loki" {
  count = local.data_and_ai.s3_bucket_observability_arn != null ? 1 : 0

  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [local.data_and_ai.s3_bucket_observability_arn]
  }

  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = ["${local.data_and_ai.s3_bucket_observability_arn}/*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:GenerateDataKey",
      "kms:DescribeKey",
    ]
    resources = [local.infrastructure.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "loki" {
  count = local.data_and_ai.s3_bucket_observability_arn != null ? 1 : 0

  name   = "s3-loki-storage"
  role   = aws_iam_role.loki[0].id
  policy = data.aws_iam_policy_document.loki[0].json
}

resource "aws_eks_pod_identity_association" "loki" {
  count = local.data_and_ai.s3_bucket_observability_arn != null ? 1 : 0

  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "loki"
  role_arn        = aws_iam_role.loki[0].arn
}

#######################################
# Tempo Role
#######################################
# Used by Tempo for S3 trace storage backend

resource "aws_iam_role" "tempo" {
  count = local.data_and_ai.s3_bucket_observability_arn != null ? 1 : 0

  name = "${module.naming.id}-tempo"

  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-tempo"
  }
}

data "aws_iam_policy_document" "tempo" {
  count = local.data_and_ai.s3_bucket_observability_arn != null ? 1 : 0

  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [local.data_and_ai.s3_bucket_observability_arn]
  }

  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = ["${local.data_and_ai.s3_bucket_observability_arn}/tempo/*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:GenerateDataKey",
      "kms:DescribeKey",
    ]
    resources = [local.infrastructure.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "tempo" {
  count = local.data_and_ai.s3_bucket_observability_arn != null ? 1 : 0

  name   = "s3-tempo-storage"
  role   = aws_iam_role.tempo[0].id
  policy = data.aws_iam_policy_document.tempo[0].json
}

resource "aws_eks_pod_identity_association" "tempo" {
  count = local.data_and_ai.s3_bucket_observability_arn != null ? 1 : 0

  cluster_name    = aws_eks_cluster.main.name
  namespace       = "unique"
  service_account = "tempo"
  role_arn        = aws_iam_role.tempo[0].arn
}

#######################################
# Peer Pods (cloud-api-adaptor) Role
#######################################
# One EC2 instance per Conduct sandbox. Pod Identity, not the node role: that
# role is shared by every pool and reachable from any pod via IMDS.

# cloud-api-adaptor refuses to start unless it is handed a role ARN and a web
# identity token file, which Pod Identity does not set.
resource "aws_iam_openid_connect_provider" "eks" {
  url            = aws_eks_cluster.main.identity[0].oidc[0].issuer
  client_id_list = ["sts.amazonaws.com"]

  tags = {
    Name = "${module.naming.id}-eks-oidc"
  }
}

# Both paths on one role: the adaptor assumes it through the OIDC provider, the
# reclaimer keeps using Pod Identity.
data "aws_iam_policy_document" "peer_pods_assume" {
  source_policy_documents = [data.aws_iam_policy_document.pod_identity_assume.json]

  statement {
    sid     = "CloudApiAdaptorWebIdentity"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.eks.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.eks_oidc_host}:sub"
      values   = ["system:serviceaccount:sbx:cloud-api-adaptor"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.eks_oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "peer_pods" {
  name                 = "${module.naming.id}-peer-pods"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.peer_pods_assume.json

  tags = {
    Name = "${module.naming.id}-peer-pods"
  }
}

data "aws_iam_policy_document" "peer_pods" {
  #checkov:skip=CKV_AWS_111: see docs/security-baseline.md; the wildcards are tag-conditioned
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md; RunInstances cannot be resource-scoped for every created type
  statement {
    sid    = "DescribeForPodVMPlacement"
    effect = "Allow"
    actions = [
      "ec2:DescribeImages",
      "ec2:DescribeInstances",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeVolumes",
      # Checked on teardown even when no address was ever allocated.
      "ec2:DescribeAddresses",
    ]
    resources = ["*"]
  }

  # RunInstances is authorized per created resource, and the adaptor tags only
  # the instance -- so only that ARN carries the tag condition.
  statement {
    sid     = "RunPodVMTaggedResources"
    effect  = "Allow"
    actions = ["ec2:RunInstances"]
    resources = [
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*",
    ]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/PeerPod"
      values   = ["true"]
    }
  }

  statement {
    sid     = "RunPodVMSupportingResources"
    effect  = "Allow"
    actions = ["ec2:RunInstances"]
    resources = [
      "arn:aws:ec2:${var.aws_region}::image/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:volume/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:network-interface/*",
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:subnet/${local.peer_pods_subnet_id}",
      aws_security_group.peer_pods.arn,
    ]
  }

  # Tagging only as part of a create, so the adaptor cannot relabel an instance
  # it does not own to bring it into scope of the statements above.
  statement {
    sid       = "TagOnCreateOnly"
    effect    = "Allow"
    actions   = ["ec2:CreateTags"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances"]
    }
  }

  # Termination limited to instances the adaptor tagged on the way up. This is
  # what stops a compromised adaptor stopping cluster nodes.
  # Launching from an encrypted AMI makes EC2 create a grant on the caller's
  # behalf; without these the RunInstances above fails with an opaque error.
  statement {
    sid    = "KMSForPodVMVolume"
    effect = "Allow"
    actions = [
      "kms:CreateGrant",
      "kms:ListGrants",
      "kms:RevokeGrant",
    ]
    resources = [local.infrastructure.kms_key_arn]
    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
  }

  statement {
    sid    = "KMSDescribeAndDecryptPodVMVolume"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:DescribeKey",
      "kms:GenerateDataKeyWithoutPlaintext",
      "kms:ReEncryptFrom",
      "kms:ReEncryptTo",
    ]
    resources = [local.infrastructure.kms_key_arn]
  }

  statement {
    sid       = "TerminatePodVMOnly"
    effect    = "Allow"
    actions   = ["ec2:TerminateInstances"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/PeerPod"
      values   = ["true"]
    }
  }
}

resource "aws_iam_role_policy" "peer_pods_ec2" {
  #checkov:skip=CKV_AWS_111: see docs/security-baseline.md
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md
  name   = "peer-pods-ec2-launch"
  role   = aws_iam_role.peer_pods.id
  policy = data.aws_iam_policy_document.peer_pods.json
}

# Only peerpod-ctrl: an association for the adaptor would take precedence over
# the OIDC provider, and EKS would stop injecting what it needs.
resource "aws_eks_pod_identity_association" "peer_pods_ctrl" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "sbx"
  service_account = "peerpodctrl-controller-manager"
  role_arn        = aws_iam_role.peer_pods.arn
}

#######################################
# VPC CNI Role
#######################################
# CA 7.4: the CNI's permissions belong to the CNI, not to every pod that can
# reach the node's credentials. Paired with an IMDS hop limit of 1, which stops
# a pod reaching the node role at all.

resource "aws_iam_role" "vpc_cni" {
  name                 = "${module.naming.id}-vpc-cni"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_assume.json

  tags = {
    Name = "${module.naming.id}-vpc-cni"
  }
}

resource "aws_iam_role_policy_attachment" "vpc_cni" {
  role       = aws_iam_role.vpc_cni.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_eks_pod_identity_association" "vpc_cni" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "aws-node"
  role_arn        = aws_iam_role.vpc_cni.arn
}
