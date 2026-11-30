#######################################
# CA 14.2 baseline — the data stores this layer creates
#######################################
# R10 Aurora, R11 ElastiCache, R14 Bedrock. Every description begins with its
# playbook URL: the quarterly C2 check greps descriptions for the wiki path.

locals {
  # Empty base means no link rather than a dangling page number, so an
  # installation that has not mirrored the playbooks reads cleanly.
  playbook_aurora    = var.playbook_base_url == "" ? "" : "${var.playbook_base_url}/2929721424 — "
  playbook_valkey    = var.playbook_base_url == "" ? "" : "${var.playbook_base_url}/2948562955 — "
  playbook_bedrock   = var.playbook_base_url == "" ? "" : "${var.playbook_base_url}/2947842096 — "
  alerts_topic       = local.infrastructure.sns_topic_alerts_arn
  aurora_alarm_scope = { DBClusterIdentifier = aws_rds_cluster.postgres.cluster_identifier }
}

#######################################
# R10 — Aurora
#######################################

resource "aws_cloudwatch_metric_alarm" "aurora_cpu" {
  alarm_name          = "${module.naming.id}-aurora-cpu"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3
  metric_name         = "CPUUtilization"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = var.aurora_cpu_alarm_percent
  alarm_description   = "${local.playbook_aurora}Aurora CPU above ${var.aurora_cpu_alarm_percent}% for 15 minutes. Three periods, not one: a migration or a backup window raises CPU briefly and should not page."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]
  dimensions          = local.aurora_alarm_scope
}

resource "aws_cloudwatch_metric_alarm" "aurora_freeable_memory" {
  alarm_name          = "${module.naming.id}-aurora-freeable-memory"
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 3
  metric_name         = "FreeableMemory"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = var.aurora_freeable_memory_alarm_bytes
  alarm_description   = "${local.playbook_aurora}Aurora freeable memory below ${var.aurora_freeable_memory_alarm_bytes} bytes. Absolute rather than a percentage, because the metric is reported in bytes and the instance class can change under it."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]
  dimensions          = local.aurora_alarm_scope
}

resource "aws_cloudwatch_metric_alarm" "aurora_connections" {
  alarm_name          = "${module.naming.id}-aurora-connections"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3
  metric_name         = "DatabaseConnections"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Maximum"
  threshold           = var.aurora_connections_alarm_count
  alarm_description   = "${local.playbook_aurora}Aurora connections above ${var.aurora_connections_alarm_count}. A connection leak shows here long before the database refuses work."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]
  dimensions          = local.aurora_alarm_scope
}

# Only meaningful with a reader: a single-instance cluster has nothing to lag.
resource "aws_cloudwatch_metric_alarm" "aurora_replica_lag" {
  count = var.aurora_instance_count > 1 ? 1 : 0

  alarm_name          = "${module.naming.id}-aurora-replica-lag"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3
  metric_name         = "AuroraReplicaLag"
  namespace           = "AWS/RDS"
  period              = 300
  statistic           = "Average"
  threshold           = var.aurora_replica_lag_alarm_ms
  alarm_description   = "${local.playbook_aurora}Aurora replica lag above ${var.aurora_replica_lag_alarm_ms} ms. A reader this far behind serves answers the writer has already superseded."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]
  dimensions          = local.aurora_alarm_scope
}

#######################################
# R11 — ElastiCache
#######################################

# Of the two, only the eviction-counted percentage is published per replication
# group; DatabaseMemoryUsagePercentage and Evictions carry CacheClusterId.
resource "aws_cloudwatch_metric_alarm" "valkey_memory" {
  alarm_name          = "${module.naming.id}-valkey-memory"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 3
  metric_name         = "DatabaseMemoryUsageCountedForEvictPercentage"
  namespace           = "AWS/ElastiCache"
  period              = 300
  statistic           = "Average"
  threshold           = var.valkey_memory_alarm_percent
  alarm_description   = "${local.playbook_valkey}cache memory above ${var.valkey_memory_alarm_percent}% of what counts towards eviction. Past this the cache starts evicting, and the eviction alarm follows rather than leads."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]

  dimensions = {
    ReplicationGroupId = aws_elasticache_replication_group.redis.replication_group_id
  }
}

# Named rather than read from member_clusters, which is computed: a for_each
# over it cannot be resolved at plan time on a first install.
resource "aws_cloudwatch_metric_alarm" "valkey_evictions" {
  for_each = toset([
    for i in range(var.elasticache_num_cache_nodes) :
    format("%s-%03d", aws_elasticache_replication_group.redis.replication_group_id, i + 1)
  ])

  alarm_name          = "${module.naming.id}-valkey-evictions-${each.value}"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "Evictions"
  namespace           = "AWS/ElastiCache"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_valkey}cache node ${each.value} is evicting keys. Zero is the threshold because an eviction means the working set no longer fits, whatever the rate."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]

  dimensions = {
    CacheClusterId = each.value
  }
}

#######################################
# R14 — Bedrock
#######################################

resource "aws_cloudwatch_metric_alarm" "bedrock_throttles" {
  alarm_name          = "${module.naming.id}-bedrock-throttles"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "InvocationThrottles"
  namespace           = "AWS/Bedrock"
  period              = 300
  statistic           = "Sum"
  threshold           = var.bedrock_throttle_alarm_count
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_bedrock}Bedrock is throttling invocations. Throttling is the signal that a quota, not the model, is the limit."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]
}

# datapoints_to_alarm defaults to evaluation_periods, which would require two
# breaching periods in a row; one error is enough to report.
resource "aws_cloudwatch_metric_alarm" "bedrock_server_errors" {
  alarm_name          = "${module.naming.id}-bedrock-server-errors"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  datapoints_to_alarm = 1
  metric_name         = "InvocationServerErrors"
  namespace           = "AWS/Bedrock"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_bedrock}Bedrock returned a server error. Not the caller's fault and not retryable away, so any occurrence is reported."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]
}

# Service events (an Aurora failover, an ElastiCache node replacement) are not
# metric breaches and are not covered here. Aurora needs an EventBridge rule,
# which publishes as a service principal and so needs an SNS topic policy the
# topic does not have; ElastiCache node-based clusters cannot use EventBridge at
# all and publish only to an unencrypted topic, which this installation rejects.

#######################################
# The failover half of R10 and R11
#######################################

# Aurora reports a failover as an event, not as a metric breach. The input
# transformer carries the playbook URL into the message, which is the
# convention for an event rather than an alarm.
resource "aws_cloudwatch_event_rule" "aurora_events" {
  name        = "${module.naming.id}-aurora-events"
  description = "Aurora failover and failure notifications"

  event_pattern = jsonencode({
    source        = ["aws.rds"]
    "detail-type" = ["RDS DB Cluster Event", "RDS DB Instance Event"]
    detail = {
      SourceIdentifier = [{ prefix = aws_rds_cluster.postgres.cluster_identifier }]
    }
  })

  tags = { Name = "${module.naming.id}-aurora-events" }
}

resource "aws_cloudwatch_event_target" "aurora_events" {
  rule      = aws_cloudwatch_event_rule.aurora_events.name
  target_id = "alerts"
  arn       = local.alerts_topic

  input_transformer {
    input_paths = {
      message = "$.detail.Message"
      source  = "$.detail.SourceIdentifier"
    }
    input_template = "\"${local.playbook_aurora}Aurora <source>: <message>\""
  }
}

# ElastiCache sends no failover event to EventBridge and cannot publish to an
# encrypted topic, so the failover is read from the metric instead: the node
# configured as primary is the one that should hold IsMaster.
resource "aws_cloudwatch_metric_alarm" "valkey_failover" {
  count = var.elasticache_num_cache_nodes > 1 ? 1 : 0

  alarm_name          = "${module.naming.id}-valkey-failover"
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 2
  metric_name         = "IsMaster"
  namespace           = "AWS/ElastiCache"
  period              = 60
  statistic           = "Maximum"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_description   = "${local.playbook_valkey}the cache has failed over: ${format("%s-001", aws_elasticache_replication_group.redis.replication_group_id)} is no longer the primary. It stays raised until the group is back on its configured primary."
  alarm_actions       = [local.alerts_topic]
  ok_actions          = [local.alerts_topic]

  dimensions = {
    CacheClusterId = format("%s-001", aws_elasticache_replication_group.redis.replication_group_id)
  }
}
