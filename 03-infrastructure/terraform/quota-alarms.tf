#######################################
# Usage against the quotas the layers depend on
#######################################
# The list lives with the governance layer, which is where the quota increases
# are requested; the alarms live here because this is the layer that owns the
# alerts topic.
#
# Only ten of the eighteen are here. Service Quotas publishes a usage metric
# for those and not for the rest, so the others cannot be alarmed on at all —
# the list records which is which rather than leaving the gap to be
# rediscovered.

locals {
  quota_list = yamldecode(file("${path.module}/../../02-governance/quota-list.yaml"))

  quotas_with_usage = {
    for q in local.quota_list.quotas : q.key => q
    if try(q.usage_metric, null) != null
  }
}

resource "aws_cloudwatch_metric_alarm" "quota_usage" {
  for_each = local.quotas_with_usage

  alarm_name          = "${module.naming.id}-quota-${each.key}"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  threshold           = var.quota_usage_alarm_percent
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_quotas}${each.value.name} is at or above ${var.quota_usage_alarm_percent}% of this account's quota. Requesting an increase takes days, so this fires while there is still room."
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  # Against the quota the account actually has, not the figure the list asks
  # for: an increase that was granted, or refused, is reflected without anyone
  # editing a threshold here.
  metric_query {
    id          = "pct"
    expression  = "usage / SERVICE_QUOTA(usage) * 100"
    label       = "${each.value.name} as a percentage of the quota"
    return_data = true
  }

  metric_query {
    id = "usage"
    metric {
      metric_name = "ResourceCount"
      namespace   = "AWS/Usage"
      period      = 300
      stat        = "Maximum"
      dimensions = {
        Service  = each.value.usage_metric.service
        Resource = each.value.usage_metric.resource
        Class    = each.value.usage_metric.class
        Type     = "Resource"
      }
    }
  }
}
