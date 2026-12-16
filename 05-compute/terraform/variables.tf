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

# Terraform State Configuration (for remote state access)
# These are optional - if not provided, will be computed from naming module (same as bootstrap layer)
variable "terraform_state_bucket" {
  description = "S3 bucket name for Terraform state (from bootstrap layer). If not provided, computed from naming module."
  type        = string
  default     = null
}

variable "terraform_state_kms_key_id" {
  description = "KMS key ID/ARN for Terraform state encryption (from bootstrap layer). If not provided, computed from naming module."
  type        = string
  default     = null
}

# Naming module variables
variable "org" {
  description = "Organization identifier"
  type        = string
  default     = "unique"
}

variable "org_moniker" {
  description = "Organization moniker (short abbreviation)"
  type        = string
  default     = "uq"
}

variable "product" {
  description = "Product identifier (for display and tags)"
  type        = string
}

variable "product_moniker" {
  description = "Product moniker for resource names (shortened version of product)"
  type        = string
}

variable "client_name" {
  description = "Client full name (legacy, kept for backward compatibility with tfvars)"
  type        = string
  default     = ""
}

variable "environment" {
  description = "Environment name (prod, stag, dev, sbx)"
  type        = string
}

# Governance tracking variables
variable "semantic_version" {
  description = "Semantic version (e.g., 1.0.0). Set by CI/CD"
  type        = string
  default     = "0.0.0"
}

# EKS Cluster Configuration
variable "eks_cluster_version" {
  description = "Kubernetes version for EKS cluster"
  type        = string
  default     = "1.35"
}

variable "eks_metrics_server_version" {
  description = "Version of the metrics-server addon"
  type        = string
  default     = null # null: the default version EKS ships for this cluster
}

variable "eks_ebs_csi_driver_version" {
  description = "Version of the EBS CSI driver addon"
  type        = string
  default     = null # null: the default version EKS ships for this cluster
}

variable "eks_endpoint_public_access" {
  description = "Enable public access to EKS cluster endpoint (default: false for security)"
  type        = bool
  default     = false
}

variable "eks_endpoint_private_access" {
  description = "Enable private access to EKS cluster endpoint"
  type        = bool
  default     = true
}

variable "eks_endpoint_public_access_cidrs" {
  description = "List of CIDR blocks allowed to access EKS cluster endpoint (public access). Should be empty list if endpoint_public_access is false."
  type        = list(string)
  default     = []
}

variable "eks_enabled_cluster_log_types" {
  description = "List of control plane logging types to enable"
  type        = list(string)
  default = [
    "api",
    "audit",
    "authenticator",
    "controllerManager",
    "scheduler"
  ]
}

variable "eks_cluster_log_retention_days" {
  description = "Number of days to retain EKS cluster logs in CloudWatch"
  type        = number
  default     = 7
}

# EKS Node Group Configuration
variable "eks_node_groups" {
  description = "Map of EKS node group configurations. Keys are pool names (e.g., steady, rapid)."
  type = map(object({
    instance_types  = optional(list(string), ["m6i.large"])
    capacity_type   = optional(string, "ON_DEMAND")
    disk_size       = optional(number, 100)
    desired_size    = optional(number, 0)
    min_size        = optional(number, 0)
    max_size        = optional(number, 3)
    max_unavailable = optional(number, 1)
    # A map so pools carry their own labels; the node group forwards them whole.
    labels = optional(map(string), { lifecycle = "ephemeral", scalability = "rapid" })
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
      })), [
      { key = "scalability", value = "rapid", effect = "NO_SCHEDULE" },
      { key = "lifecycle", value = "ephemeral", effect = "NO_SCHEDULE" }
    ])
    # Peer-pod image snapshots are mounted over FUSE; the EKS AL2023 image
    # carries the driver but not the mount helper that invokes it.
    install_fuse = optional(bool, false)
  }))
}

# ECR Repository Configuration
variable "ecr_repositories" {
  description = "List of ECR repositories to create"
  type = list(object({
    name                 = string
    image_tag_mutability = string
    scan_on_push         = bool
    lifecycle_policy     = optional(string)
  }))
  default = []
}

variable "ecr_lifecycle_policy" {
  description = "Default lifecycle policy for ECR repositories (JSON string)"
  type        = string
  default     = null
}

# ECR Pull Through Cache Configuration
variable "enable_dockerhub_pull_through" {
  description = "Create the Secrets Manager entry Docker Hub's pull-through cache rule authenticates with. Set this and seed the value before adding docker.io to ecr_pull_through_cache_upstream_registries."
  type        = bool
  default     = false
}

variable "ecr_pull_through_cache_upstream_registries" {
  description = "List of upstream registry prefixes to cache (e.g., ['docker.io', 'public.ecr.aws', 'uniqueapp.azurecr.io'])"
  type        = list(string)
  default     = []
}

variable "ecr_pull_through_cache_upstream_urls" {
  description = "Map of registry prefix to upstream registry URL for pull-through cache"
  type        = map(string)
  default = {
    "docker.io"       = "registry-1.docker.io"
    "public.ecr.aws"  = "public.ecr.aws"
    "quay.io"         = "quay.io"
    "gcr.io"          = "gcr.io"
    "k8s.gcr.io"      = "k8s.gcr.io"
    "ghcr.io"         = "ghcr.io"
    "registry.k8s.io" = "registry.k8s.io"
  }
  # Note: ACR URLs are dynamically added via locals based on acr_registry_url variable
}

# Route 53 DNS Configuration
# Route 53 configuration is managed in infrastructure layer
# EKS cluster endpoint DNS resolution is handled automatically by EKS-managed private hosted zone
# No manual Route 53 records are needed for kubectl access from within the VPC

# Azure Container Registry (ACR) Configuration
variable "acr_registry_url" {
  description = "Azure Container Registry URL (e.g., uniqueapp.azurecr.io)"
  type        = string
  default     = ""
}

variable "enable_podvm_image_import" {
  description = "Create the staging bucket and VM Import/Export role used to import a Conduct pod VM disk image. Enable only while importing; see 05-compute/README.md."
  type        = bool
  default     = false
}

# Sandbox isolation mode: managed per-pod microVMs on AWS Fargate.
variable "fargate_profiles" {
  description = "EKS Fargate profiles for isolating untrusted workloads (Conduct sandbox pods) on AWS-managed Firecracker microVMs. Map key = profile name; each selects pods by namespace + labels, e.g. namespace \"sbx\" with labels { \"unique.app/sandbox-template\" = \"unique-polyagent-001-fargate\" }. Empty map (default) creates only the unattached sandbox security group."
  type = map(object({
    namespace = string
    labels    = optional(map(string), {})
  }))
  default = {}

  validation {
    condition     = alltrue([for p in values(var.fargate_profiles) : length(p.labels) > 0])
    error_message = "Each Fargate profile needs labels: without them it selects every pod in its namespace, sbx-gateway included."
  }
}

#######################################
# Conduct Pod VM (peer pods)
#######################################

variable "podvm_ami_id" {
  description = "AMI for Conduct peer-pod sandbox VMs, built out of band (see the pod VM image section of 05-compute/README.md). Empty (default) skips the launch template, instance profile and role, so peer pods keep whatever placement cloud-api-adaptor is configured with."
  type        = string
  default     = ""
}

variable "podvm_instance_type" {
  description = "Instance type for Conduct peer-pod sandbox VMs. Only used when podvm_ami_id is set. The guest pulls and unpacks the sandbox image onto its scratch disk, so size this for the sandbox's own limit plus the guest's overheads, not for the image."
  type        = string
  default     = "m6i.large"
}

variable "podvm_root_volume_size" {
  description = "Root volume size in GiB for Conduct peer-pod sandbox VMs. Only used when podvm_ami_id is set."
  type        = number
  default     = 30
}

variable "enable_agentcore_web_search" {
  description = "Grant assistants-core permission to call AgentCore Web Search"
  type        = bool
  default     = true
}

variable "enable_agentcore_gateway" {
  description = "Create the AgentCore gateway exposing Web Search as an MCP tool"
  type        = bool
  default     = false
}

variable "karpenter_namespace" {
  description = "Namespace the Karpenter controller runs in; the Pod Identity association names it before the controller exists. The system ApplicationSet hard-codes unique and ignores a per-app destination."
  type        = string
  default     = "unique"
}

variable "marketplace_partner_account_id" {
  description = "Partner Central AWS account id, for the suffixed revenue-attribution tag. Null carries only the unsuffixed key."
  type        = string
  default     = null
}

variable "pim_access_entries_expected" {
  description = "This installation is assigned the engineering permission sets, so warn if no cluster access entry is created"
  type        = bool
  default     = false
}
