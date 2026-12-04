# Secrets Manager
#
# Hybrid approach:
#   - Infrastructure facts (endpoints, ports, bucket names, etc.) are managed as
#     aws_secretsmanager_secret_version by Terraform — always in sync, not sensitive.
#   - Generated credentials (passwords, encryption keys, access keys) are populated
#     by .scripts/seed-secrets.sh after terraform apply — never in Terraform state.

# ---------------------------------------------------------------------------
# PostgreSQL — infrastructure facts (Terraform-managed values)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "psql_host" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.psql_host_secret_name
  description             = "PostgreSQL host endpoint"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.psql_host_secret_name, Purpose = "database-credentials" }
}

resource "aws_secretsmanager_secret_version" "psql_host" {
  secret_id     = aws_secretsmanager_secret.psql_host.id
  secret_string = aws_rds_cluster.postgres.endpoint
}

resource "aws_secretsmanager_secret" "psql_port" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.psql_port_secret_name
  description             = "PostgreSQL port"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.psql_port_secret_name, Purpose = "database-credentials" }
}

resource "aws_secretsmanager_secret_version" "psql_port" {
  secret_id     = aws_secretsmanager_secret.psql_port.id
  secret_string = "5432"
}

resource "aws_secretsmanager_secret" "psql_username" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.psql_username_secret_name
  description             = "PostgreSQL master username"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.psql_username_secret_name, Purpose = "database-credentials" }
}

resource "aws_secretsmanager_secret_version" "psql_username" {
  secret_id     = aws_secretsmanager_secret.psql_username.id
  secret_string = "dbadmin"
}

# ---------------------------------------------------------------------------
# PostgreSQL — generated credentials (seed script only, container here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "psql_password" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.psql_password_secret_name
  description             = "PostgreSQL master password (write-only — never in Terraform state)"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.psql_password_secret_name, Purpose = "database-credentials" }
}

resource "aws_secretsmanager_secret_version" "psql_password" {
  secret_id = aws_secretsmanager_secret.psql_password.id

  # Same value and version as the cluster's master_password_wo, so both change together.
  secret_string_wo         = local.aurora_master_password
  secret_string_wo_version = var.aurora_master_password_version
}

moved {
  from = aws_secretsmanager_secret_version.psql_password[0]
  to   = aws_secretsmanager_secret_version.psql_password
}

# ---------------------------------------------------------------------------
# Redis — infrastructure facts (Terraform-managed values)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "redis_host" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.redis_host_secret_name
  description             = "Redis cluster endpoint"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.redis_host_secret_name, Purpose = "redis-credentials" }
}

resource "aws_secretsmanager_secret_version" "redis_host" {
  secret_id = aws_secretsmanager_secret.redis_host.id
  secret_string = coalesce(
    aws_elasticache_replication_group.redis.configuration_endpoint_address,
    aws_elasticache_replication_group.redis.primary_endpoint_address
  )
}

resource "aws_secretsmanager_secret" "redis_port" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.redis_port_secret_name
  description             = "Redis port"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.redis_port_secret_name, Purpose = "redis-credentials" }
}

resource "aws_secretsmanager_secret_version" "redis_port" {
  secret_id = aws_secretsmanager_secret.redis_port.id
  # Port 6380 triggers auto-TLS in Node.js chat service (see pubSub.base.ts:42)
  secret_string = "6380"
}

# ---------------------------------------------------------------------------
# Encryption Keys — generated credentials (seed script only, containers here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "encryption_key_app_repository" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.encryption_key_app_repository_secret_name
  description             = "Encryption key for application repository"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.encryption_key_app_repository_secret_name, Purpose = "encryption-key" }
}

resource "aws_secretsmanager_secret" "encryption_key_node_chat_lxm" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.encryption_key_node_chat_lxm_secret_name
  description             = "Encryption key for node chat LXM"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.encryption_key_node_chat_lxm_secret_name, Purpose = "encryption-key" }
}

resource "aws_secretsmanager_secret" "encryption_key_ingestion" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.encryption_key_ingestion_secret_name
  description             = "Encryption key for ingestion service"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.encryption_key_ingestion_secret_name, Purpose = "encryption-key" }
}

resource "aws_secretsmanager_secret" "elasticsearch_password_ingestion" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.elasticsearch_password_ingestion_secret_name
  description             = "Elasticsearch password for the ingestion service's own user"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.elasticsearch_password_ingestion_secret_name, Purpose = "service-password" }
}

resource "aws_secretsmanager_secret" "qdrant_api_key" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.qdrant_api_key_secret_name
  description             = "API key Qdrant requires, and its callers send"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.qdrant_api_key_secret_name, Purpose = "api-key" }
}

resource "aws_secretsmanager_secret" "litellm_virtual_key_chat" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.litellm_virtual_key_chat_secret_name
  description             = "LiteLLM virtual key the chat service sends instead of the master key"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.litellm_virtual_key_chat_secret_name, Purpose = "api-key" }
}

resource "aws_secretsmanager_secret" "litellm_virtual_key_ingestion" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.litellm_virtual_key_ingestion_secret_name
  description             = "LiteLLM virtual key the ingestion service sends instead of the master key"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.litellm_virtual_key_ingestion_secret_name, Purpose = "api-key" }
}

resource "aws_secretsmanager_secret" "litellm_virtual_key_ingestion_worker" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.litellm_virtual_key_ingestion_worker_secret_name
  description             = "LiteLLM virtual key the ingestion worker sends instead of the master key"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.litellm_virtual_key_ingestion_worker_secret_name, Purpose = "api-key" }
}

# ---------------------------------------------------------------------------
# Zitadel — generated credentials (seed script only, containers here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "zitadel_db_user_password" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.zitadel_db_user_password_secret_name
  description             = "Zitadel database user password"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.zitadel_db_user_password_secret_name, Purpose = "zitadel" }
}

resource "aws_secretsmanager_secret" "zitadel_master_key" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.zitadel_master_key_secret_name
  description             = "Zitadel master key"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.zitadel_master_key_secret_name, Purpose = "zitadel" }
}

# Zitadel FirstInstance bootstrap admin password.
# Consumed only by the `zitadel setup` job, which seeds the first IAM_OWNER human
# so an operator can log in once and mint the PAT that setup-zitadel.sh needs.
# Zitadel forces a password change at first login, so this value is single-use.
resource "aws_secretsmanager_secret" "zitadel_firstinstance_password" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.zitadel_firstinstance_password_secret_name
  description             = "Zitadel FirstInstance bootstrap admin password (single-use — Zitadel forces a change at first login)"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.zitadel_firstinstance_password_secret_name, Purpose = "zitadel" }
}

# Zitadel PAT (placeholder — must be set manually after Zitadel deployment)
resource "aws_secretsmanager_secret" "zitadel_pat" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.zitadel_pat_secret_name
  description             = "Zitadel Personal Access Token (PAT) - must be set manually"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.zitadel_pat_secret_name, Purpose = "zitadel" }
}

# ---------------------------------------------------------------------------
# RabbitMQ — generated credentials (seed script only, container here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "rabbitmq_password_chat" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.rabbitmq_password_chat_secret_name
  description             = "RabbitMQ password for chat service"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.rabbitmq_password_chat_secret_name, Purpose = "rabbitmq" }
}

# ---------------------------------------------------------------------------
# PostgreSQL Connection Strings — contain password (seed script only, containers here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "psql_connection_string" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  for_each = var.postgresql_databases

  name                    = "psql-connection-string-${each.key}"
  description             = "PostgreSQL connection string for ${each.key} database"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = "psql-connection-string-${each.key}", Purpose = "database-credentials" }
}

# ---------------------------------------------------------------------------
# LiteLLM — generated credentials (seed script only, containers here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "litellm_proxy_master_key" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.litellm_proxy_master_key_secret_name
  description             = "LiteLLM proxy master key"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.litellm_proxy_master_key_secret_name, Purpose = "litellm" }
}

resource "aws_secretsmanager_secret" "litellm_salt_key" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.litellm_salt_key_secret_name
  description             = "LiteLLM salt key for hashing"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.litellm_salt_key_secret_name, Purpose = "litellm" }
}

# OpenAI endpoint definitions — contains LiteLLM master key (seed script only, container here)
resource "aws_secretsmanager_secret" "azure_openai_endpoint_definitions" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.azure_openai_endpoint_definitions_secret_name
  description             = "OpenAI endpoint definitions pointing to LiteLLM proxy (Bedrock backend)"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.azure_openai_endpoint_definitions_secret_name, Purpose = "litellm" }
}



# ---------------------------------------------------------------------------
# S3 Bucket Config — infrastructure facts (Terraform-managed values)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "s3_application_data_bucket" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.s3_application_data_bucket_secret_name
  description             = "S3 bucket name for application data"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.s3_application_data_bucket_secret_name, Purpose = "s3-config" }
}

resource "aws_secretsmanager_secret_version" "s3_application_data_bucket" {
  secret_id     = aws_secretsmanager_secret.s3_application_data_bucket.id
  secret_string = aws_s3_bucket.application_data.id
}

resource "aws_secretsmanager_secret" "s3_ai_data_bucket" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.s3_ai_data_bucket_secret_name
  description             = "S3 bucket name for AI data"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.s3_ai_data_bucket_secret_name, Purpose = "s3-config" }
}

resource "aws_secretsmanager_secret_version" "s3_ai_data_bucket" {
  secret_id     = aws_secretsmanager_secret.s3_ai_data_bucket.id
  secret_string = aws_s3_bucket.ai_data.id
}

resource "aws_secretsmanager_secret" "s3_application_data_bucket_arn" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.s3_application_data_bucket_arn_secret_name
  description             = "S3 bucket ARN for application data"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.s3_application_data_bucket_arn_secret_name, Purpose = "s3-config" }
}

resource "aws_secretsmanager_secret_version" "s3_application_data_bucket_arn" {
  secret_id     = aws_secretsmanager_secret.s3_application_data_bucket_arn.id
  secret_string = aws_s3_bucket.application_data.arn
}

resource "aws_secretsmanager_secret" "s3_ai_data_bucket_arn" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.s3_ai_data_bucket_arn_secret_name
  description             = "S3 bucket ARN for AI data"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.s3_ai_data_bucket_arn_secret_name, Purpose = "s3-config" }
}

resource "aws_secretsmanager_secret_version" "s3_ai_data_bucket_arn" {
  secret_id     = aws_secretsmanager_secret.s3_ai_data_bucket_arn.id
  secret_string = aws_s3_bucket.ai_data.arn
}

# ---------------------------------------------------------------------------
# RDS CA Certificate Bundle — public certificate (Terraform-managed value)
# ---------------------------------------------------------------------------

data "http" "rds_ca_bundle" {
  url = "https://truststore.pki.rds.amazonaws.com/${var.aws_region}/${var.aws_region}-bundle.pem"
}

resource "aws_secretsmanager_secret" "rds_ca_bundle" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = var.rds_ca_bundle_secret_name
  description             = "RDS CA certificate bundle for ${var.aws_region}"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = var.rds_ca_bundle_secret_name, Purpose = "rds-ssl" }
}

resource "aws_secretsmanager_secret_version" "rds_ca_bundle" {
  secret_id     = aws_secretsmanager_secret.rds_ca_bundle.id
  secret_string = data.http.rds_ca_bundle.response_body
}

# ---------------------------------------------------------------------------
# Observability — generated credentials (seed script only, containers here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "slack_webhook_url" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = "alertmanager-slack-webhook-url"
  description             = "Slack webhook URL for AlertManager notifications"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = "alertmanager-slack-webhook-url", Purpose = "observability" }
}

resource "aws_secretsmanager_secret" "grafana_admin_password" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = "grafana-admin-password"
  description             = "Grafana admin password for self-hosted instance"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = "grafana-admin-password", Purpose = "observability" }
}

# ---------------------------------------------------------------------------
# ArgoCD — GitHub App credentials (seed script only, container here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "argocd_github_app" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = "argocd-github-app"
  description             = "ArgoCD GitHub App credentials (app ID, installation ID, private key)"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = "argocd-github-app", Purpose = "argocd" }
}

# ---------------------------------------------------------------------------
# Google Search — API token (seed script only, container here)
# ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "google_search_api_key" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = "google-search-api-key"
  description             = "Google Search API key"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = "google-search-api-key", Purpose = "search" }
}

# ---------------------------------------------------------------------------
# Credential store — how the pipeline reaches the external secrets
# ---------------------------------------------------------------------------
# The one credential placed by hand; everything else derives from it.
# Shape and setup: 06-applications/README.md, "Seeding from CI".

resource "aws_secretsmanager_secret" "ci_credential_store" {
  #checkov:skip=CKV2_AWS_57: see docs/security-baseline.md
  name                    = "ci-credential-store"
  description             = "Credential-store access for the deploy pipeline (seed script only)"
  recovery_window_in_days = var.secrets_recovery_window_days
  kms_key_id              = local.infrastructure.kms_key_secrets_manager_arn

  tags = { Name = "ci-credential-store", Purpose = "ci" }
}
