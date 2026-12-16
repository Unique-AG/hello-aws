#######################################
# Outputs
#######################################
#
# Output values for the compute layer.
# These can be referenced by other layers or external systems.
#######################################

# EKS Cluster Outputs
output "eks_cluster_id" {
  description = "ID of the EKS cluster"
  value       = aws_eks_cluster.main.id
}

output "eks_cluster_arn" {
  description = "ARN of the EKS cluster"
  value       = aws_eks_cluster.main.arn
}

output "eks_cluster_name" {
  description = "Name of the EKS cluster"
  value       = aws_eks_cluster.main.name
}

output "eks_cluster_endpoint" {
  description = "Endpoint for EKS control plane"
  value       = aws_eks_cluster.main.endpoint
}

output "eks_cluster_version" {
  description = "Kubernetes version of the EKS cluster"
  value       = aws_eks_cluster.main.version
}

output "eks_cluster_security_group_id" {
  description = "Security group ID attached to the EKS cluster"
  value       = aws_security_group.eks_cluster.id
}

output "eks_node_security_group_id" {
  description = "Security group ID attached to the EKS nodes"
  value       = aws_security_group.eks_nodes.id
}

output "eks_node_group_ids" {
  description = "Map of EKS node group names to IDs"
  value       = { for k, v in aws_eks_node_group.pool : k => v.id }
}

output "eks_node_group_arns" {
  description = "Map of EKS node group names to ARNs"
  value       = { for k, v in aws_eks_node_group.pool : k => v.arn }
}

# ECR Repository Outputs
output "ecr_repository_urls" {
  description = "Map of ECR repository names to repository URLs"
  value = {
    for repo in var.ecr_repositories : repo.name => aws_ecr_repository.main[repo.name].repository_url
  }
}

output "ecr_repository_arns" {
  description = "Map of ECR repository names to repository ARNs"
  value = {
    for repo in var.ecr_repositories : repo.name => aws_ecr_repository.main[repo.name].arn
  }
}

# ECR Pull Through Cache Outputs
output "ecr_pull_through_cache_registry_urls" {
  description = "Map of pull-through cache registry prefixes to ECR registry URLs for pulling cached images"
  value = {
    for prefix in var.ecr_pull_through_cache_upstream_registries : prefix => "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com/${prefix}"
  }
}

output "ecr_registry_url" {
  description = "Base ECR registry URL (e.g., 123456789012.dkr.ecr.eu-central-2.amazonaws.com)"
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
}

output "ecr_pull_through_cache_rule_ids" {
  description = "Map of pull-through cache registry prefixes to rule IDs"
  value = {
    for prefix, rule in aws_ecr_pull_through_cache_rule.main : prefix => rule.id
  }
}

# Azure Container Registry Outputs
output "acr_secret_arn" {
  description = "ARN of the Secrets Manager secret containing ACR credentials"
  value       = var.acr_registry_url != "" ? try(aws_secretsmanager_secret.acr_credentials[0].arn, null) : null
}

output "acr_pull_through_cache_url" {
  description = "ECR pull-through cache URL for Azure Container Registry"
  value       = var.acr_registry_url != "" ? "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com/${var.acr_registry_url}" : null
}

# ECR Image Scanning Outputs
output "ecr_image_scan_event_rule_arn" {
  description = "ARN of the EventBridge rule for ECR image scan findings"
  value       = aws_cloudwatch_event_rule.ecr_image_scan.arn
}

# AWS Account and Region
output "aws_region" {
  description = "AWS region where resources are deployed"
  value       = var.aws_region
}

output "aws_account_id" {
  description = "AWS account ID"
  value       = data.aws_caller_identity.current.account_id
}

# Pod Identity Role Outputs
output "pod_identity_ebs_csi_role_arn" {
  description = "IAM role ARN for EBS CSI driver"
  value       = aws_iam_role.ebs_csi.arn
}

output "pod_identity_cluster_secrets_role_arn" {
  description = "IAM role ARN for cluster secrets service account"
  value       = aws_iam_role.cluster_secrets.arn
}

output "pod_identity_assistants_core_role_arn" {
  description = "IAM role ARN for Assistants Core service"
  value       = aws_iam_role.assistants_core.arn
}

output "pod_identity_cert_manager_route53_role_arn" {
  description = "IAM role ARN for cert-manager Route 53 DNS-01 validation"
  value       = aws_iam_role.cert_manager_route53.arn
}

output "pod_identity_litellm_role_arn" {
  description = "IAM role ARN for LiteLLM proxy"
  value       = aws_iam_role.litellm.arn
}

output "pod_identity_chat_role_arn" {
  description = "IAM role ARN for chat service"
  value       = aws_iam_role.chat.arn
}

output "pod_identity_ingestion_role_arn" {
  description = "IAM role ARN for ingestion service"
  value       = aws_iam_role.ingestion.arn
}

output "pod_identity_ingestion_worker_role_arn" {
  description = "IAM role ARN for ingestion-worker service"
  value       = aws_iam_role.ingestion_worker.arn
}

output "pod_identity_speech_role_arn" {
  description = "IAM role ARN for speech service"
  value       = aws_iam_role.speech.arn
}

# Pod Identity Role: AWS Load Balancer Controller
output "pod_identity_aws_lb_controller_role_arn" {
  description = "IAM role ARN for AWS Load Balancer Controller"
  value       = aws_iam_role.aws_lb_controller.arn
}

# Pod Identity Role: Prometheus
output "pod_identity_prometheus_role_arn" {
  description = "IAM role ARN for Prometheus remote-write to AMP"
  value       = try(aws_iam_role.prometheus[0].arn, null)
}

# Pod Identity Role: Grafana Pod
output "pod_identity_grafana_pod_role_arn" {
  description = "IAM role ARN for self-hosted Grafana"
  value       = try(aws_iam_role.grafana_pod[0].arn, null)
}

# Pod Identity Role: Loki
output "pod_identity_loki_role_arn" {
  description = "IAM role ARN for Loki S3 storage"
  value       = try(aws_iam_role.loki[0].arn, null)
}

# Pod Identity Role: Tempo
output "pod_identity_tempo_role_arn" {
  description = "IAM role ARN for Tempo S3 storage"
  value       = try(aws_iam_role.tempo[0].arn, null)
}

output "peer_pods_role_arn" {
  description = "IAM role assumed by cloud-api-adaptor and peerpod-ctrl via Pod Identity"
  value       = aws_iam_role.peer_pods.arn
}

output "peer_pods_security_group_id" {
  description = "Security group attached to Conduct sandbox pod VMs"
  value       = aws_security_group.peer_pods.id
}

output "peer_pods_subnet_id" {
  description = "Subnet the Conduct sandbox pod VMs launch into"
  value       = local.peer_pods_subnet_id
}

output "podvm_launch_template_name" {
  description = "Launch template cloud-api-adaptor launches peer-pod sandboxes from; empty when podvm_ami_id is unset. Set PODVM_LAUNCHTEMPLATE_NAME to this and USE_PODVM_LAUNCHTEMPLATE to true."
  value       = try(aws_launch_template.podvm[0].name, "")
}

output "podvm_import_bucket" {
  description = "Staging bucket for pod VM disk image imports (null unless enable_podvm_image_import)"
  value       = var.enable_podvm_image_import ? aws_s3_bucket.podvm_import[0].id : null
}

output "podvm_import_role_name" {
  description = "Role VM Import/Export assumes to read a staged pod VM image (null unless enable_podvm_image_import)"
  value       = var.enable_podvm_image_import ? aws_iam_role.podvm_import[0].name : null
}

# Karpenter. The NodePool and EC2NodeClass are Kubernetes objects rendered
# elsewhere; these are the AWS names they have to reference.
output "karpenter_node_role_name" {
  description = "IAM role Karpenter's instances run as; the EC2NodeClass names it in spec.role"
  value       = aws_iam_role.karpenter_node.name
}

output "karpenter_interruption_queue_name" {
  description = "SQS queue the controller reads interruption events from"
  value       = aws_sqs_queue.karpenter_interruption.name
}

output "karpenter_controller_role_arn" {
  description = "Role the controller assumes through its Pod Identity association"
  value       = aws_iam_role.karpenter_controller.arn
}

# PIM access. The governance layer that grants StartSession needs the document
# by name, and the entries report which profiles the lookup actually found.
output "eks_api_tunnel_document_name" {
  description = "Session document that forwards only to this cluster's API endpoint; grant ssm:StartSession on this rather than on the AWS remote-host document"
  value       = aws_ssm_document.eks_api_tunnel.name
}

output "pim_access_entry_profiles" {
  description = "Permission sets that had a role in this account and therefore got an access entry; empty where Identity Center has created none"
  value       = sort(keys(aws_eks_access_entry.pim))
}
