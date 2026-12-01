resource "aws_cloudwatch_log_group" "infrastructure" {
  name              = "${module.naming.log_group_prefix}/infrastructure"
  retention_in_days = var.environment == "sbx" ? var.cloudwatch_log_retention_days : max(var.cloudwatch_log_retention_days, 365)
  kms_key_id        = aws_kms_key.cloudwatch_logs.arn

  tags = {
    Name    = "log-${module.naming.id}-infrastructure"
    Purpose = "infrastructure-logs"
  }
}

# SNS Topic for Infrastructure Alerts
resource "aws_sns_topic" "alerts" {
  name              = "${module.naming.id}-infrastructure-alerts"
  kms_master_key_id = aws_kms_key.general.arn

  tags = {
    Name    = "${module.naming.id}-infrastructure-alerts"
    Purpose = "infrastructure-alerts"
  }
}

resource "aws_sns_topic_subscription" "alert_email" {
  count = length(var.alert_email_endpoints)

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email_endpoints[count.index]
}

# NAT Gateway ErrorPortAllocation Alarm
resource "aws_cloudwatch_metric_alarm" "nat_error_port_allocation" {
  count = var.enable_nat_gateway ? local.nat_gateway_count : 0

  alarm_name          = "${module.naming.id}-nat-${count.index + 1}-error-port-allocation"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "ErrorPortAllocation"
  namespace           = "AWS/NATGateway"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  alarm_description   = "${local.playbook_user_path}Source-port allocation failures on NAT gateway ${count.index + 1}. The port limit is per destination, so some connection attempts from the private subnets routed through this gateway fail while others still succeed."
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  dimensions = {
    NatGatewayId = aws_nat_gateway.main[count.index].id
  }
}

# NAT Gateway PacketsDropCount Alarm
resource "aws_cloudwatch_metric_alarm" "nat_packets_drop" {
  count = var.enable_nat_gateway ? local.nat_gateway_count : 0

  alarm_name          = "${module.naming.id}-nat-${count.index + 1}-packets-drop"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "PacketsDropCount"
  namespace           = "AWS/NATGateway"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  alarm_description   = "${local.playbook_user_path}Dropped packets on NAT gateway ${count.index + 1}, on the egress path shared by every private subnet routed through it."
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  dimensions = {
    NatGatewayId = aws_nat_gateway.main[count.index].id
  }
}

#######################################
# CA 14.2 baseline — load balancer rows
#######################################
# Each description begins with its playbook URL: the quarterly C2 check greps
# alarm descriptions for the wiki path, so the form matters.

locals {
  # Empty base means no link rather than a dangling page number, so an
  # installation that has not mirrored the playbooks reads cleanly.
  playbook_user_path = var.playbook_base_url == "" ? "" : "${var.playbook_base_url}/2914942977 — "
  playbook_quotas    = var.playbook_base_url == "" ? "" : "${var.playbook_base_url}/2914942977 — "
}

# R1 (Critical) — the user path's error rate against its availability
# objective, measured at the load balancer. The gateway half is a Prometheus
# rule on Kong, which uses the same two windows and the same figure.
#
# Not a flat threshold: 0.05% of requests over five minutes is noise on a quiet
# installation. This is the usual multi-window burn rate — the budget is only
# reported as spent when both a one-hour and a five-minute window agree, which
# is what "fires first, before the month is at risk" asks for.

locals {
  # 99.95% a month leaves 0.05% of requests, about 22 minutes of a 30-day month.
  user_path_error_budget_percent = 100 - var.user_path_availability_objective_percent

  # 14.4x the sustainable rate spends 2% of the month's budget in an hour.
  user_path_fast_burn_percent = 14.4 * local.user_path_error_budget_percent
}

resource "aws_cloudwatch_metric_alarm" "alb_user_path_burn" {
  for_each = var.enable_ingress_nlb ? { "5m" = 300, "1h" = 3600 } : {}

  alarm_name          = "${module.naming.id}-alb-user-path-burn-${each.key}"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  threshold           = local.user_path_fast_burn_percent
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_user_path}5xx above ${local.user_path_fast_burn_percent}% of requests over ${each.key}. One window of the burn-rate pair; the composite alarm is the one that reports."

  # A rate, not a count: a busy installation and a quiet one should alarm at
  # the same quality of service.
  # The volume gate comes first. A rate over a handful of requests is not a
  # rate: at one request a minute a single 5xx is 20% over five minutes and
  # 1.67% over an hour, and both clear the threshold. Below the floor the
  # window reports zero, and a hard outage is covered by the unhealthy-target
  # alarm and by WorkloadNoReadyReplica rather than by a ratio.
  metric_query {
    id          = "error_rate"
    expression  = "IF(requests >= ${var.user_path_min_requests_per_window}, 100 * (elb5xx + target5xx) / requests, 0)"
    label       = "5xx as a percentage of requests over ${each.key}"
    return_data = true
  }

  metric_query {
    id = "elb5xx"
    metric {
      metric_name = "HTTPCode_ELB_5XX_Count"
      namespace   = "AWS/ApplicationELB"
      period      = each.value
      stat        = "Sum"
      dimensions  = { LoadBalancer = aws_lb.cloudfront[0].arn_suffix }
    }
  }

  metric_query {
    id = "target5xx"
    metric {
      metric_name = "HTTPCode_Target_5XX_Count"
      namespace   = "AWS/ApplicationELB"
      period      = each.value
      stat        = "Sum"
      dimensions  = { LoadBalancer = aws_lb.cloudfront[0].arn_suffix }
    }
  }

  metric_query {
    id = "requests"
    metric {
      metric_name = "RequestCount"
      namespace   = "AWS/ApplicationELB"
      period      = each.value
      stat        = "Sum"
      dimensions  = { LoadBalancer = aws_lb.cloudfront[0].arn_suffix }
    }
  }
}

# Only this one notifies. Either window alone is noise.
resource "aws_cloudwatch_composite_alarm" "alb_user_path_error_budget" {
  count = var.enable_ingress_nlb ? 1 : 0

  alarm_name        = "${module.naming.id}-alb-user-path-error-budget"
  alarm_description = "${local.playbook_user_path}the user path is spending its error budget 14.4x faster than ${var.user_path_availability_objective_percent}% a month allows, over both an hour and five minutes. Left alone it spends 2% of the month in an hour."
  alarm_actions     = [aws_sns_topic.alerts.arn]
  ok_actions        = [aws_sns_topic.alerts.arn]

  alarm_rule = join(" AND ", [
    for w in ["1h", "5m"] : "ALARM(${aws_cloudwatch_metric_alarm.alb_user_path_burn[w].alarm_name})"
  ])
}

# R1 (Critical) — nothing registered to serve the user path. The unhealthy
# alarm below cannot see this: a deregistered target is not an unhealthy one,
# so an empty group reports zero unhealthy. RequestCount is only published
# while a group has targets, so the burn alarms go quiet too and the ratio
# reads as healthy. Missing data is breaching here for that reason.
resource "aws_cloudwatch_metric_alarm" "alb_no_healthy_targets" {
  count = var.enable_ingress_nlb ? 1 : 0

  alarm_name          = "${module.naming.id}-alb-no-healthy-targets"
  comparison_operator = "LessThanThreshold"
  evaluation_periods  = 2
  metric_name         = "HealthyHostCount"
  namespace           = "AWS/ApplicationELB"
  period              = 60
  statistic           = "Maximum"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_description   = "${local.playbook_user_path}nothing is registered and healthy behind the internal ALB, so the user path returns 503 before a target is chosen. Independent of request volume, unlike the burn-rate alarms."
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  dimensions = {
    LoadBalancer = aws_lb.cloudfront[0].arn_suffix
    TargetGroup  = aws_lb_target_group.ingress_nlb[0].arn_suffix
  }
}

# R12 (Warning) — load balancer targets unhealthy.
resource "aws_cloudwatch_metric_alarm" "alb_unhealthy_targets" {
  count = var.enable_ingress_nlb ? 1 : 0

  alarm_name          = "${module.naming.id}-alb-unhealthy-targets"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "UnHealthyHostCount"
  namespace           = "AWS/ApplicationELB"
  period              = 60
  statistic           = "Maximum"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_user_path}the internal ALB has an unhealthy target. Targets are the ingress NLB's own endpoints, one per private subnet, so one unhealthy target is an availability zone off the user path."
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  dimensions = {
    LoadBalancer = aws_lb.cloudfront[0].arn_suffix
    TargetGroup  = aws_lb_target_group.ingress_nlb[0].arn_suffix
  }
}

#######################################
# Who may publish to the alerts topic
#######################################
# Replacing the default policy is deliberate. The default allows any principal
# the account owns, which covers CloudWatch's in-account calls but not a
# service principal such as EventBridge. Each publisher is named instead.

data "aws_iam_policy_document" "alerts" {
  statement {
    sid    = "OwnerManagesTheTopic"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions = [
      "SNS:GetTopicAttributes",
      "SNS:SetTopicAttributes",
      "SNS:AddPermission",
      "SNS:RemovePermission",
      "SNS:DeleteTopic",
      "SNS:Subscribe",
      "SNS:ListSubscriptionsByTopic",
      "SNS:Publish",
    ]

    resources = [aws_sns_topic.alerts.arn]
  }

  statement {
    sid       = "CloudWatchAlarmsPublish"
    effect    = "Allow"
    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  statement {
    sid       = "EventBridgeRulesPublish"
    effect    = "Allow"
    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts.json
}
