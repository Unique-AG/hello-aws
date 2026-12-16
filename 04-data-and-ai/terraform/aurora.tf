# VPC data source for CIDR-based security group rules
data "aws_vpc" "main" {
  id = local.infrastructure.vpc_id
}

# DB Subnet Group
resource "aws_db_subnet_group" "main" {
  name       = "subnet-group-${module.naming.id}-aurora"
  subnet_ids = local.infrastructure.isolated_subnet_ids

  tags = {
    Name    = "subnet-group-${module.naming.id}-aurora"
    Purpose = "aurora-subnet-group"
  }
}

# Security Group for Aurora
resource "aws_security_group" "aurora" {
  name        = "${module.naming.id}-aurora"
  description = "Security group for Aurora PostgreSQL cluster"
  vpc_id      = local.infrastructure.vpc_id

  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name    = "sg-${module.naming.id}-aurora"
    Purpose = "aurora-security-group"
  }
}

# Every node and every pod ENI carries the workload group from 03, which exists so
# a rule here can name the client rather than its address (CA 8.2).
resource "aws_vpc_security_group_ingress_rule" "aurora_from_workloads" {
  security_group_id            = aws_security_group.aurora.id
  description                  = "PostgreSQL from in-VPC workloads"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = local.infrastructure.workload_security_group_id
}

# psql from the operations box is a manual path that has to keep working.
resource "aws_vpc_security_group_ingress_rule" "aurora_from_management_server" {
  security_group_id            = aws_security_group.aurora.id
  description                  = "PostgreSQL from the management server"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = local.infrastructure.management_server_sg_id
}

resource "aws_vpc_security_group_egress_rule" "aurora_to_vpc" {
  security_group_id = aws_security_group.aurora.id
  description       = "Allow outbound to VPC"
  ip_protocol       = "-1"
  cidr_ipv4         = data.aws_vpc.main.cidr_block
}

# Opened on every run but sent only when aurora_master_password_version changes; never stored.
# Alphanumeric because the seeded connection strings embed it.
ephemeral "random_password" "aurora_master" {
  length  = 32
  special = false
}

locals {
  aurora_master_password = coalesce(var.aurora_master_password, ephemeral.random_password.aurora_master.result)
}

# Aurora PostgreSQL Cluster
resource "aws_rds_cluster" "postgres" {
  #checkov:skip=CKV_AWS_162: see docs/security-baseline.md
  #checkov:skip=CKV2_AWS_8: see docs/security-baseline.md
  #checkov:skip=CKV2_AWS_27: see docs/security-baseline.md
  cluster_identifier           = "aurora-${module.naming.id}-postgres"
  engine                       = "aurora-postgresql"
  engine_version               = var.aurora_engine_version
  database_name                = var.aurora_database_name
  master_username              = "dbadmin"
  master_password_wo           = local.aurora_master_password
  master_password_wo_version   = var.aurora_master_password_version
  backup_retention_period      = var.aurora_backup_retention_period
  preferred_backup_window      = var.aurora_preferred_backup_window
  preferred_maintenance_window = var.aurora_preferred_maintenance_window

  db_subnet_group_name            = aws_db_subnet_group.main.name
  vpc_security_group_ids          = [aws_security_group.aurora.id]
  storage_encrypted               = true
  kms_key_id                      = local.infrastructure.kms_key_general_arn
  enabled_cloudwatch_logs_exports = ["postgresql"]
  copy_tags_to_snapshot           = true
  deletion_protection             = var.aurora_deletion_protection
  skip_final_snapshot             = var.aurora_skip_final_snapshot
  final_snapshot_identifier       = var.aurora_skip_final_snapshot ? null : "aurora-${module.naming.id}-postgres-final"
  engine_mode                     = "provisioned"

  # Aurora reaches 18 from 14 in one step, but refuses any major move without
  # this; it gates such an upgrade, it does not schedule one.
  allow_major_version_upgrade = true

  # Left false, RDS parks the modification in the maintenance window and the
  # apply still reports success, so this layer's own plan cannot converge.
  apply_immediately = var.aurora_apply_immediately

  tags = merge(local.backup_tag, {
    Name                  = "aurora-${module.naming.id}-postgres"
    Purpose               = "postgresql-database"
    "data:Classification" = var.data_classification
  })

  # Nothing else orders these two, and RDS creating the group first would fail
  # the apply with a group that already exists.
  depends_on = [aws_cloudwatch_log_group.aurora_postgresql]
}

# Aurora PostgreSQL Cluster Instances
resource "aws_rds_cluster_instance" "postgres" {
  #checkov:skip=CKV_AWS_118: see docs/security-baseline.md
  count              = var.aurora_instance_count
  identifier         = "aurora-${module.naming.id}-postgres-${count.index + 1}"
  cluster_identifier = aws_rds_cluster.postgres.id
  instance_class     = var.aurora_instance_class
  engine             = aws_rds_cluster.postgres.engine
  engine_version     = aws_rds_cluster.postgres.engine_version

  apply_immediately               = var.aurora_apply_immediately
  auto_minor_version_upgrade      = true
  performance_insights_enabled    = var.aurora_performance_insights_enabled
  performance_insights_kms_key_id = var.aurora_performance_insights_enabled ? local.infrastructure.kms_key_general_arn : null

  tags = {
    Name    = "aurora-${module.naming.id}-postgres-${count.index + 1}"
    Purpose = "postgresql-instance"
  }
}

# RDS creates this group itself the first time the cluster exports a log, with
# no retention and no key — the logs then sit unencrypted and never expire.
# Declaring it means the cluster writes into a group this layer owns.
resource "aws_cloudwatch_log_group" "aurora_postgresql" {
  name              = "/aws/rds/cluster/aurora-${module.naming.id}-postgres/postgresql"
  retention_in_days = max(var.cloudwatch_log_retention_days, 365)
  kms_key_id        = local.infrastructure.kms_key_cloudwatch_logs_arn

  # Dropping this resource should hand the group back, not delete the database's
  # logs; its own retention still expires them.
  skip_destroy = true

  tags = {
    Name                  = "log-${module.naming.id}-aurora-postgresql"
    Purpose               = "aurora-postgresql-logs"
    "data:Classification" = var.data_classification
  }
}

# An installation that exported a log before this existed already has the
# group, and creating it again would fail. Adopting it keeps those logs. A
# fresh installation has nothing to adopt, so the import must not be attempted
# there: importing an object that is not there is an error, not a no-op.
import {
  for_each = var.adopt_existing_aurora_log_group ? toset(["adopt"]) : toset([])

  to = aws_cloudwatch_log_group.aurora_postgresql
  id = "/aws/rds/cluster/aurora-${module.naming.id}-postgres/postgresql"
}
