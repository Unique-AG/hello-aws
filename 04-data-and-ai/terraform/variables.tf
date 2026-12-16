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

variable "environment" {
  description = "Environment name (prod, stag, dev, sbx)"
  type        = string
}

variable "semantic_version" {
  description = "Semantic version (e.g., 1.0.0). Set by CI/CD"
  type        = string
  default     = "0.0.0"
}

# Terraform State Configuration (for remote state access)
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

# Managed Prometheus
variable "enable_managed_prometheus" {
  description = "Enable Amazon Managed Service for Prometheus"
  type        = bool
  default     = true
}

# Managed Grafana
variable "enable_managed_grafana" {
  description = "Enable Amazon Managed Grafana"
  type        = bool
  default     = true
}

# Bedrock
variable "bedrock_geo_prefix" {
  description = "Prefix of the system cross-region inference profiles: us, eu, apac or global. Null derives it from aws_region."
  type        = string
  default     = null
}

variable "bedrock_inference_profiles" {
  description = "Application inference profiles for cost tracking and CloudWatch metrics. source_type 'inference-profile' wraps the <geo>.<model_id> cross-region profile (geo overrides bedrock_geo_prefix per entry); 'foundation-model' wraps an in-region model."
  type = map(object({
    model_id    = string
    source_type = optional(string, "inference-profile")
    geo         = optional(string)
  }))
  default = {
    # Frontier chat models, through the region's cross-region profiles
    "claude-opus-5-5" = { model_id = "anthropic.claude-opus-5-5" }
    # GPT-6 publishes only us.* and global.* system profiles, so a non-US region
    # must override these; "global" is a data-residency decision, not a default.
    "gpt-6-astra" = { model_id = "openai.gpt-6-astra", geo = "us" }
    "gpt-6-sol"   = { model_id = "openai.gpt-6-sol", geo = "us" }
    "gpt-6-luna"  = { model_id = "openai.gpt-6-luna", geo = "us" }
    # Embeddings: Cohere Embed v4, which LiteLLM invokes by this profile's ARN
    "cohere-embed-v4" = { model_id = "cohere.embed-v4:0" }
  }
}

# CloudWatch
variable "cloudwatch_log_retention_days" {
  description = "Number of days to retain CloudWatch logs"
  type        = number
  default     = 30
}

# Aurora PostgreSQL
variable "aurora_engine_version" {
  description = "Aurora PostgreSQL engine version"
  type        = string
  default     = "18.6"
}

variable "aurora_database_name" {
  description = "Name of the default database to create"
  type        = string
  default     = "appdb"
}

variable "postgresql_databases" {
  description = "Map of databases to create with connection string secrets"
  type = map(object({
    name = string
  }))
  default = {
    "app-repository"   = { name = "app_repository" }
    "chat"             = { name = "chat" }
    "ingestion"        = { name = "ingestion" }
    "litellm"          = { name = "litellm" }
    "scope-management" = { name = "scope_management" }
    "theme"            = { name = "theme" }
  }
}

variable "psql_host_secret_name" {
  description = "Secret name for PostgreSQL host"
  type        = string
  default     = "psql-host"
}

variable "psql_port_secret_name" {
  description = "Secret name for PostgreSQL port"
  type        = string
  default     = "psql-port"
}

variable "psql_username_secret_name" {
  description = "Secret name for PostgreSQL username"
  type        = string
  default     = "psql-username"
}

variable "psql_password_secret_name" {
  description = "Secret name for PostgreSQL password"
  type        = string
  default     = "psql-password"
}

variable "redis_host_secret_name" {
  description = "Secret name for Redis host"
  type        = string
  default     = "redis-host"
}

variable "redis_port_secret_name" {
  description = "Secret name for Redis port"
  type        = string
  default     = "redis-port"
}

variable "encryption_key_app_repository_secret_name" {
  description = "Secret name for application repository encryption key"
  type        = string
  default     = "encryption-key-app-repository"
}

variable "encryption_key_node_chat_lxm_secret_name" {
  description = "Secret name for node chat LXM encryption key"
  type        = string
  default     = "encryption-key-node-chat-lxm"
}

variable "encryption_key_ingestion_secret_name" {
  description = "Secret name for ingestion encryption key"
  type        = string
  default     = "encryption-key-ingestion"
}

variable "elasticsearch_password_ingestion_secret_name" {
  description = "Secret name for the ingestion service's Elasticsearch password"
  type        = string
  default     = "elasticsearch-password-ingestion"
}

variable "qdrant_api_key_secret_name" {
  description = "Secret name for the Qdrant API key"
  type        = string
  default     = "qdrant-api-key"
}

variable "litellm_virtual_key_chat_secret_name" {
  description = "Secret name for the LiteLLM virtual key used by the chat service"
  type        = string
  default     = "litellm-virtual-key-chat"
}

variable "litellm_virtual_key_ingestion_secret_name" {
  description = "Secret name for the LiteLLM virtual key used by the ingestion service"
  type        = string
  default     = "litellm-virtual-key-ingestion"
}

variable "litellm_virtual_key_ingestion_worker_secret_name" {
  description = "Secret name for the LiteLLM virtual key used by the ingestion worker"
  type        = string
  default     = "litellm-virtual-key-ingestion-worker"
}

variable "zitadel_db_user_password_secret_name" {
  description = "Secret name for Zitadel database user password"
  type        = string
  default     = "zitadel-db-user-password"
}

variable "zitadel_master_key_secret_name" {
  description = "Secret name for Zitadel master key"
  type        = string
  default     = "zitadel-master-key"
}

variable "zitadel_firstinstance_password_secret_name" {
  description = "Secret name for the Zitadel FirstInstance bootstrap admin password"
  type        = string
  default     = "zitadel-firstinstance-password"
}

variable "zitadel_pat_secret_name" {
  description = "Secret name for Zitadel PAT"
  type        = string
  default     = "manual-zitadel-scope-mgmt-pat"
}

variable "rabbitmq_password_chat_secret_name" {
  description = "Secret name for RabbitMQ password for chat service"
  type        = string
  default     = "rabbitmq-password-chat"
}

variable "s3_force_destroy" {
  description = "Allow Terraform to destroy non-empty S3 buckets. Set true only for sandbox teardown."
  type        = bool
  default     = false
}

variable "enable_s3_vpc_only_policy" {
  description = "Attach VPC-only bucket policies to S3 buckets. Disable temporarily when deploying from outside the VPC."
  type        = bool
  default     = true
}

variable "s3_application_data_bucket_secret_name" {
  description = "Secret name for S3 application data bucket name"
  type        = string
  default     = "s3-application-data-bucket"
}

variable "s3_application_data_bucket_arn_secret_name" {
  description = "Secret name for S3 application data bucket ARN"
  type        = string
  default     = "s3-application-data-bucket-arn"
}

variable "s3_ai_data_bucket_secret_name" {
  description = "Secret name for S3 AI data bucket name"
  type        = string
  default     = "s3-ai-data-bucket"
}

variable "s3_ai_data_bucket_arn_secret_name" {
  description = "Secret name for S3 AI data bucket ARN"
  type        = string
  default     = "s3-ai-data-bucket-arn"
}

variable "s3_access_key_id_secret_name" {
  description = "Secret name for S3 access key ID"
  type        = string
  default     = "s3-access-key-id"
}

variable "s3_secret_access_key_secret_name" {
  description = "Secret name for S3 secret access key"
  type        = string
  default     = "s3-secret-access-key"
}

variable "s3_endpoint_secret_name" {
  description = "Secret name for S3 endpoint URL"
  type        = string
  default     = "s3-endpoint"
}

variable "s3_region_secret_name" {
  description = "Secret name for S3 region"
  type        = string
  default     = "s3-region"
}

variable "azure_openai_endpoint_definitions_secret_name" {
  description = "Secret name for OpenAI endpoint definitions (points to LiteLLM proxy)"
  type        = string
  default     = "azure-openai-endpoint-definitions"
}

variable "litellm_proxy_master_key_secret_name" {
  description = "Secret name for LiteLLM proxy master key"
  type        = string
  default     = "litellm-proxy-master-key"
}

variable "litellm_salt_key_secret_name" {
  description = "Secret name for LiteLLM salt key"
  type        = string
  default     = "litellm-salt-key"
}



variable "rds_ca_bundle_secret_name" {
  description = "Secret name for RDS CA certificate bundle"
  type        = string
  default     = "rds-ca-bundle"
}

variable "aurora_master_password" {
  description = "Aurora master password (ephemeral — never stored in state or plan output). Unset: Terraform generates one."
  type        = string
  sensitive   = true
  ephemeral   = true
  default     = null
}

variable "aurora_master_password_version" {
  description = "Bump to write a new master password to Aurora and the psql-password secret together"
  type        = number
  default     = 1
}

variable "aurora_instance_class" {
  description = "Instance class for Aurora cluster instances"
  type        = string
  default     = "db.r6g.large"
}

variable "aurora_instance_count" {
  description = "Number of Aurora instances in the cluster"
  type        = number
  default     = 2
}

variable "aurora_backup_retention_period" {
  description = "Number of days to retain automated backups"
  type        = number
  default     = 7
}

variable "aurora_preferred_backup_window" {
  description = "Preferred backup window (UTC)"
  type        = string
  default     = "03:00-04:00"
}

variable "aurora_preferred_maintenance_window" {
  description = "Preferred maintenance window (UTC)"
  type        = string
  default     = "sun:04:00-sun:05:00"
}

variable "aurora_deletion_protection" {
  description = "Enable deletion protection for Aurora cluster"
  type        = bool
  default     = true
}

variable "aurora_skip_final_snapshot" {
  description = "Skip final snapshot when deleting cluster"
  type        = bool
  default     = false
}

variable "aurora_performance_insights_enabled" {
  description = "Enable Performance Insights for Aurora instances"
  type        = bool
  default     = true
}

# ElastiCache Redis
variable "elasticache_engine_version" {
  description = "ElastiCache Valkey engine version. 7.2 is the version AWS documents a rollback to Redis OSS 7.1 from."
  type        = string
  default     = "7.2"
}

variable "elasticache_node_type" {
  description = "ElastiCache node instance type"
  type        = string
  default     = "cache.r7g.large"
}

variable "elasticache_num_cache_nodes" {
  description = "Number of cache nodes in the replication group"
  type        = number
  default     = 2
}

variable "elasticache_parameter_family" {
  description = "ElastiCache parameter family; must match the engine version's family"
  type        = string
  default     = "valkey7"
}

variable "elasticache_automatic_failover_enabled" {
  description = "Enable automatic failover for ElastiCache"
  type        = bool
  default     = true
}

variable "elasticache_multi_az_enabled" {
  description = "Enable Multi-AZ for ElastiCache"
  type        = bool
  default     = true
}

variable "elasticache_snapshot_retention_limit" {
  description = "Number of days to retain ElastiCache snapshots"
  type        = number
  default     = 5
}

variable "elasticache_snapshot_window" {
  description = "Daily time range for ElastiCache snapshots (UTC)"
  type        = string
  default     = "03:00-05:00"
}

variable "elasticache_maintenance_window" {
  description = "Weekly maintenance window for ElastiCache (UTC)"
  type        = string
  default     = "sun:05:00-sun:06:00"
}

# Secrets Manager
variable "secrets_recovery_window_days" {
  description = "Number of days before permanently deleting secrets (0 for immediate deletion in dev/sbx)"
  type        = number
  default     = 30
}

# VPC Endpoints
variable "enable_aurora_endpoint" {
  description = "Enable Aurora (RDS API) Interface Endpoint"
  type        = bool
  default     = true
}

variable "enable_elasticache_endpoint" {
  description = "Enable ElastiCache Interface Endpoint"
  type        = bool
  default     = true
}

variable "vpc_endpoint_policy_org_id" {
  description = "AWS Organization id to limit interface endpoint access to. Null limits to this account instead."
  type        = string
  default     = null
}

variable "data_classification" {
  description = "Class for stores that can hold customer data, chosen when the installation is set up. PA 4.1 puts customer content and everything derived from it at C2, and C3 only where the installation may receive customer identifying data. No default: the owner chooses."
  type        = string

  validation {
    condition     = contains(["C2", "C3"], var.data_classification)
    error_message = "data_classification must be C2 or C3."
  }
}

#######################################
# CA 14.2 alarm thresholds
#######################################
# The statement asks that the threshold sit in the alarm. These are the
# starting values, chosen to match each playbook's Alerts row; an installation
# with a different shape of load moves them here rather than in the alarm.

variable "aurora_cpu_alarm_percent" {
  description = "Aurora CPU percentage, averaged over 15 minutes, that raises the warning."
  type        = number
  default     = 80
}

variable "aurora_freeable_memory_alarm_bytes" {
  description = "Aurora freeable memory below which the warning is raised. Absolute because the metric is in bytes; raise it with the instance class."
  type        = number
  default     = 536870912 # 512 MiB
}

variable "aurora_connections_alarm_count" {
  description = "Aurora connection count that raises the warning. Aurora's max_connections scales with instance memory, so this is a floor to be reviewed per installation rather than a derived figure."
  type        = number
  default     = 150
}

variable "aurora_replica_lag_alarm_ms" {
  description = "Aurora replica lag in milliseconds that raises the warning. Only alarmed when the cluster has a reader."
  type        = number
  default     = 1000
}

variable "valkey_memory_alarm_percent" {
  description = "Cache memory percentage that raises the warning, ahead of the eviction alarm."
  type        = number
  default     = 80
}

variable "bedrock_throttle_alarm_count" {
  description = "Throttled Bedrock invocations in a five-minute period, over two periods, that raise the warning. Zero means any sustained throttling is reported."
  type        = number
  default     = 0
}

variable "playbook_base_url" {
  description = "Where this installation's operational playbooks live, without a trailing slash, for example https://wiki.example.com/wiki/spaces/OPS/pages. Empty leaves the alarms without a link rather than a broken one. The page identifiers after it are the ones Unique publishes; an installation with its own playbooks sets this only once they are mirrored."
  type        = string
  default     = ""
}

variable "adopt_existing_aurora_log_group" {
  description = "Take over the Postgres log group RDS created before Terraform declared it. True only for an installation that exported a log first; a fresh one has nothing to adopt and the import would fail."
  type        = bool
  default     = false
}

variable "marketplace_partner_account_id" {
  description = "Partner Central AWS account id, for the suffixed revenue-attribution tag. Null carries only the unsuffixed key."
  type        = string
  default     = null
}

variable "aurora_apply_immediately" {
  description = "Apply Aurora modifications at once rather than in the maintenance window"
  type        = bool
  default     = false
}
