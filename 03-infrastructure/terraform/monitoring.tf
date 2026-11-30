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
  alarm_description   = "NAT Gateway ${count.index + 1} port allocation errors detected"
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
  alarm_description   = "NAT Gateway ${count.index + 1} is dropping packets"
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
  playbook_user_path = "https://unique-ch.atlassian.net/wiki/spaces/AWS/pages/2914942977"
}

# R1 (Critical) — the user path's error rate above its objective, measured at
# the load balancer. The gateway half of this row is a Prometheus rule on Kong.
resource "aws_cloudwatch_metric_alarm" "alb_user_path_error_rate" {
  count = var.enable_ingress_nlb ? 1 : 0

  alarm_name          = "${module.naming.id}-alb-user-path-error-rate"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  threshold           = var.user_path_error_rate_objective_percent
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_user_path} — 5xx responses exceed ${var.user_path_error_rate_objective_percent}% of requests on the internal ALB. The objective comes from the Incident Response Process uptime target (OM 4.2), which is stricter than any customer agreement, so this fires before an agreement is at risk."
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  # A rate, not a count: a busy installation and a quiet one should alarm at
  # the same quality of service.
  metric_query {
    id          = "error_rate"
    expression  = "100 * (elb5xx + target5xx) / IF(requests > 0, requests, 1)"
    label       = "5xx as a percentage of requests"
    return_data = true
  }

  metric_query {
    id = "elb5xx"
    metric {
      metric_name = "HTTPCode_ELB_5XX_Count"
      namespace   = "AWS/ApplicationELB"
      period      = 300
      stat        = "Sum"
      dimensions  = { LoadBalancer = aws_lb.cloudfront[0].arn_suffix }
    }
  }

  metric_query {
    id = "target5xx"
    metric {
      metric_name = "HTTPCode_Target_5XX_Count"
      namespace   = "AWS/ApplicationELB"
      period      = 300
      stat        = "Sum"
      dimensions  = { LoadBalancer = aws_lb.cloudfront[0].arn_suffix }
    }
  }

  metric_query {
    id = "requests"
    metric {
      metric_name = "RequestCount"
      namespace   = "AWS/ApplicationELB"
      period      = 300
      stat        = "Sum"
      dimensions  = { LoadBalancer = aws_lb.cloudfront[0].arn_suffix }
    }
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
  alarm_description   = "${local.playbook_user_path} — the internal ALB has an unhealthy target. Targets are the ingress NLB's own endpoints, one per private subnet, so one unhealthy target is an availability zone off the user path."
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
