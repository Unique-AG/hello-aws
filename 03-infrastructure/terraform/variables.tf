variable "aws_region" {
  description = "The AWS region where resources will be created"
  type        = string
  default     = "us-east-1"
}

variable "aws_account_id" {
  description = "AWS account ID (for deterministic naming, recommended for CI/CD)"
  type        = string
  default     = null
}

variable "org" {
  description = "Organization identifier"
  type        = string
}

variable "org_moniker" {
  description = "Organization moniker (short abbreviation)"
  type        = string
}

variable "product" {
  description = "Product identifier (for display and tags)"
  type        = string
}

variable "product_moniker" {
  description = "Product moniker for resource names (shortened version of product)"
  type        = string
}

variable "environment" {
  description = "Environment name (prod, stag, dev, sbx)"
  type        = string
}

variable "org_domain" {
  description = "Organization domain for tags (e.g., example.com). Omitted from tags if null."
  type        = string
  default     = null
}

variable "data_residency" {
  description = "Data residency region for tags (e.g., switzerland, eu). Omitted from tags if null."
  type        = string
  default     = null
}

variable "pipeline" {
  description = "CI/CD pipeline identifier for tags"
  type        = string
  default     = "github-actions"
}

variable "semantic_version" {
  description = "Semantic version (e.g., 1.0.0). Set by CI/CD"
  type        = string
  default     = "0.0.0"
}

# VPC Configuration
variable "vpc_cidr" {
  description = "CIDR block for the VPC (subnet layout assumes /19 or larger)"
  type        = string
  default     = "10.0.0.0/19"
}

variable "enable_nat_gateway" {
  description = "Enable NAT Gateway for private subnets. Refused in production by the validation below."
  type        = bool
  default     = true
  validation {
    # single_nat_gateway guards one-vs-per-zone; without this, false guards
    # nothing at all and a production plan passes with zero NAT gateways.
    condition     = contains(["sbx", "dev"], var.environment) || var.enable_nat_gateway
    error_message = "A production environment needs a NAT Gateway in each zone: set enable_nat_gateway = true, or name the environment sbx or dev."
  }
}

variable "availability_zone_count" {
  description = "Number of Availability Zones to use (1-3)"
  type        = number
  default     = 3
  validation {
    condition     = var.availability_zone_count >= 1 && var.availability_zone_count <= 3
    error_message = "availability_zone_count must be between 1 and 3."
  }
  validation {
    # Only sbx and dev may sit below the floor; an unrecognised environment
    # name is treated as production, so a new installation fails closed.
    condition     = contains(["sbx", "dev"], var.environment) || var.availability_zone_count >= 3
    error_message = "A production environment needs three Availability Zones: set availability_zone_count = 3, or name the environment sbx or dev."
  }
}

variable "single_nat_gateway" {
  description = "Use a single NAT Gateway instead of one per AZ. Refused in production by the validation below."
  type        = bool
  default     = false
  validation {
    condition     = contains(["sbx", "dev"], var.environment) || !var.single_nat_gateway
    error_message = "A production environment needs one NAT Gateway per zone: set single_nat_gateway = false, or name the environment sbx or dev."
  }
}

variable "enable_secondary_cidr" {
  description = "Enable secondary CIDR block (100.64.0.0/20) for EKS pod networking"
  type        = bool
  default     = false
}

variable "enable_dns_hostnames" {
  description = "Enable DNS hostnames in the VPC"
  type        = bool
  default     = true
}

variable "enable_dns_support" {
  description = "Enable DNS support in the VPC"
  type        = bool
  default     = true
}

# VPC Endpoints Configuration
variable "enable_s3_gateway_endpoint" {
  description = "Enable S3 Gateway Endpoint (free, required for ECR image layers)"
  type        = bool
  default     = true
}

variable "enable_kms_endpoint" {
  description = "Enable KMS Interface Endpoint"
  type        = bool
  default     = true
}

variable "enable_secrets_manager_endpoint" {
  description = "Enable Secrets Manager Interface Endpoint"
  type        = bool
  default     = true
}

variable "enable_ecr_endpoints" {
  description = "Enable ECR Interface Endpoints (API and Docker registry)"
  type        = bool
  default     = true
}

variable "enable_cloudwatch_endpoints" {
  description = "Enable CloudWatch Interface Endpoints (Logs and Metrics)"
  type        = bool
  default     = true
}

variable "enable_prometheus_endpoint" {
  description = "Enable Managed Prometheus Interface Endpoint"
  type        = bool
  default     = true
}

variable "enable_bedrock_endpoint" {
  description = "Enable Bedrock Interface Endpoint"
  type        = bool
  default     = true
}

variable "enable_agentcore_endpoint" {
  description = "Enable Bedrock AgentCore data plane Interface Endpoint"
  type        = bool
  default     = true
}

variable "enable_sts_endpoint" {
  description = "Enable STS Interface Endpoint (required for IRSA token exchange)"
  type        = bool
  default     = true
}

variable "enable_eks_endpoint" {
  description = "Enable EKS Interface Endpoint (required for internal-only EKS deployments)"
  type        = bool
  default     = true
}

variable "enable_eks_auth_endpoint" {
  description = "Enable EKS Auth Interface Endpoint (required for EKS Pod Identity token exchange)"
  type        = bool
  default     = true
}

variable "enable_ec2_endpoint" {
  description = "Enable EC2 Interface Endpoint (required for EC2 API access from management server)"
  type        = bool
  default     = true
}

variable "enable_ssm_endpoints" {
  description = "Enable Systems Manager Interface Endpoints (required for Session Manager/bastion)"
  type        = bool
  default     = true
}

# KMS Configuration
variable "kms_deletion_window" {
  description = "Number of days to wait before deleting KMS keys (default: 30 days for production, override with 0 for immediate deletion in dev/sbx)"
  type        = number
  default     = 30 # Production default - override with 0 in dev/sbx for immediate deletion
}

variable "kms_enable_rotation" {
  description = "Enable automatic key rotation for KMS keys"
  type        = bool
  default     = true
}

# CloudWatch Configuration
variable "cloudwatch_log_retention_days" {
  description = "Number of days to retain CloudWatch logs (default: 30 days for production, override with 7 for fast teardown in dev/sbx)"
  type        = number
  default     = 30 # Production default - override in dev/sbx for fast teardown, prod can override with 90
}

# Managed Prometheus Configuration
variable "enable_managed_prometheus" {
  description = "Enable Amazon Managed Service for Prometheus (creates KMS key in infrastructure layer)"
  type        = bool
  default     = true
}

# Bastion and Management Server Configuration
variable "enable_management_server" {
  description = "Enable EC2 management server (jump server)"
  type        = bool
  default     = true
}

variable "management_server_instance_type" {
  description = "EC2 instance type for management server"
  type        = string
  default     = "t3.micro"
}

variable "management_server_ami" {
  description = "AMI ID for management server. Use a pre-baked golden AMI with tools installed. If empty, uses latest Amazon Linux 2023 base."
  type        = string
  default     = ""
}

variable "management_server_disk_size" {
  description = "Root disk size in GB for management server"
  type        = number
  default     = 20
}

variable "management_server_monitoring" {
  description = "Enable detailed CloudWatch monitoring for management server"
  type        = bool
  default     = true
}

# Monitoring and Alerting Configuration
variable "alert_email_endpoints" {
  description = "List of email addresses to receive infrastructure alerts via SNS"
  type        = list(string)
  default     = []
}

# GitHub Runners Configuration
variable "enable_github_runners" {
  description = "Enable GitHub Actions self-hosted runners infrastructure"
  type        = bool
  default     = false
}

# Transit Gateway Configuration
variable "transit_gateway_id" {
  description = "Transit Gateway ID to attach the VPC to (from connectivity layer). If not provided, Transit Gateway attachment will be skipped."
  type        = string
  default     = null
}

# Connectivity Account Configuration
variable "connectivity_account_id" {
  description = "AWS account ID of the connectivity account. Required when enable_connectivity_account_role is true."
  type        = string
  default     = null
}

variable "alb_ingress_from_cloudfront_service_sg" {
  description = "Admit the VPC-origin ALB only from CloudFront's service security group instead of the managed prefix list. CloudFront creates that group with the VPC origin, so leave this false on a first apply."
  type        = bool
  default     = false
}

variable "vpc_endpoint_policy_org_id" {
  description = "AWS Organization id to limit interface endpoint access to. Null limits to this account instead."
  type        = string
  default     = null
}

variable "enable_connectivity_account_role" {
  description = "Whether to create a cross-account IAM role for the connectivity account to discover resources (Transit Gateway, EKS, ALBs)"
  type        = bool
  default     = false
}

variable "data_classification" {
  description = "Class for stores that can hold customer data, chosen when the installation is set up. PA 4.1 puts customer content and everything derived from it at C2, and C3 only where the installation may receive customer identifying data. No default: the owner chooses."
  type        = string

  validation {
    condition     = contains(["C2", "C3"], var.data_classification)
    error_message = "data_classification must be C2 or C3."
  }
}

variable "user_path_min_requests_per_window" {
  description = "Requests a burn-rate window needs before its error rate is judged. One error in 139 requests already reaches the 0.72% threshold, so a floor well above that is what stops a single failure paging; the five-minute window is the binding one. A number for the on-call owners to set."
  type        = number
  default     = 1000

  validation {
    condition     = var.user_path_min_requests_per_window >= 1
    error_message = "user_path_min_requests_per_window must be at least 1."
  }
}

variable "user_path_availability_objective_percent" {
  description = "Monthly availability objective for the user path, from the Incident Response Process uptime target (OM 4.2). The error budget and the burn-rate alarm thresholds are derived from it; do not set a rate here."
  type        = number
  default     = 99.95

  validation {
    condition     = var.user_path_availability_objective_percent > 0 && var.user_path_availability_objective_percent < 100
    error_message = "user_path_availability_objective_percent must be above 0 and below 100."
  }
}

variable "playbook_base_url" {
  description = "Where this installation's operational playbooks live, without a trailing slash, for example https://wiki.example.com/wiki/spaces/OPS/pages. Empty leaves the alarms without a link rather than a broken one. The page identifiers after it are the ones Unique publishes; an installation with its own playbooks sets this only once they are mirrored."
  type        = string
  default     = ""
}

variable "quota_usage_alarm_percent" {
  description = "Percentage of an account quota at which its usage alarm fires. Requesting an increase takes days, so this is set to leave room rather than to report the breach."
  type        = number
  default     = 80

  validation {
    condition     = var.quota_usage_alarm_percent > 0 && var.quota_usage_alarm_percent < 100
    error_message = "quota_usage_alarm_percent must be above 0 and below 100."
  }
}

variable "slack_workspace_id" {
  description = "Slack workspace that AWS Chatbot is authorised against, the team id beginning with T. It only exists after someone completes the OAuth flow once in the Chatbot console, so it cannot be derived. Empty leaves alerts unrouted."
  type        = string
  default     = ""
}

variable "slack_alert_channel_id" {
  description = "Slack channel that receives the alerts, the id at the end of the channel's link. Empty leaves alerts unrouted."
  type        = string
  default     = ""
}

# Appended rather than filed beside the other management-server variables:
# checkov stops evaluating a security group rule in alb-cloudfront.tf when a
# variable is declared mid-file here, losing five checks with no warning.
variable "management_server_replace_token" {
  description = "Bumped by the scheduled run to replace the management server on a cadence. Any changed value replaces it; the value itself carries no meaning."
  type        = string
  default     = ""
}

variable "marketplace_partner_account_id" {
  description = "Partner Central AWS account id, for the suffixed revenue-attribution tag. Null carries only the unsuffixed key."
  type        = string
  default     = null
}
