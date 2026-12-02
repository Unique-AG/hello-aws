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
    && try(q.usage_metric.per_key, false) == false
    && try(q.usage_metric.per_resource, false) == false
  }

  # Counted against each resource, not the account. Those series carry a
  # ResourceId dimension, and CloudWatch matches a metric on its exact set, so
  # the account-wide shape below matches nothing and reads a flat zero.
  quotas_per_resource = {
    for q in local.quota_list.quotas : q.key => q
    if try(q.usage_metric.per_resource, false)
  }

  # The one quota counted per resource rather than per account.
  per_key_quota = one([for q in local.quota_list.quotas : q if try(q.usage_metric.per_key, false)])

  # Grants are counted per key, so this one needs an alarm each rather than a
  # single account-wide figure — and naming the key is most of the diagnosis
  # when a grant leak starts.
  grant_counted_keys = merge(
    {
      general         = aws_kms_key.general.key_id
      secrets_manager = aws_kms_key.secrets_manager.key_id
      cloudwatch_logs = aws_kms_key.cloudwatch_logs.key_id
      events          = aws_kms_key.events.key_id
    },
    var.enable_managed_prometheus ? { prometheus = aws_kms_key.prometheus[0].key_id } : {}
  )
}

# SERVICE_QUOTA() resolves nothing for a metric Service Quotas does not claim,
# so the percentage has to be worked out at plan time instead of in the alarm.
data "aws_servicequotas_service_quota" "per_key" {
  service_code = local.per_key_quota.service_code
  quota_code   = local.per_key_quota.quota_code
}

resource "aws_cloudwatch_metric_alarm" "kms_grants_per_key" {
  for_each = local.grant_counted_keys

  alarm_name          = "${module.naming.id}-quota-kms-grants-${each.key}"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "ResourceCount"
  namespace           = "AWS/Usage"
  period              = 300
  statistic           = "Maximum"
  threshold           = floor(data.aws_servicequotas_service_quota.per_key.value * var.quota_usage_alarm_percent / 100)
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_quotas}Grants on the ${each.key} key have reached ${var.quota_usage_alarm_percent}% of the ${local.per_key_quota.name} quota. Grants accumulate: a service that creates one per volume or per request and never retires them reaches the limit and then cannot encrypt at all. The threshold is fixed at apply time, so a granted increase only moves it on the next run."
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  dimensions = {
    Service    = "KMS"
    Resource   = "GrantsPerKey"
    Class      = "None"
    Type       = "Resource"
    ResourceId = each.value
  }
}

# The quota behind each per-resource alarm. SERVICE_QUOTA() cannot be used in a
# Metrics Insights query, so the figure is resolved at plan time, as the per-key
# alarm does.
data "aws_servicequotas_service_quota" "per_resource" {
  for_each = local.quotas_per_resource

  service_code = each.value.service_code
  quota_code   = each.value.quota_code
}

# One alarm per quota, watching the worst resource rather than one of them.
# A Metrics Insights query covers every matching series, including ones created
# later; an alarm cannot use SEARCH, which returns one series per resource.
resource "aws_cloudwatch_metric_alarm" "quota_usage_per_resource" {
  for_each = local.quotas_per_resource

  alarm_name          = "${module.naming.id}-quota-${each.key}"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  threshold           = floor(data.aws_servicequotas_service_quota.per_resource[each.key].value * var.quota_usage_alarm_percent / 100)
  treat_missing_data  = "notBreaching"
  alarm_description   = "${local.playbook_quotas}The ${each.value.name} quota is counted against each resource, and one of them has reached ${var.quota_usage_alarm_percent}% of it. The alarm follows whichever is worst, so the resource to look at is the one nearest the limit, not the account total. The threshold is fixed at apply time, so a granted increase only moves it on the next run."
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  metric_query {
    id          = "worst"
    label       = "${each.value.name}, highest of any one resource"
    period      = 300
    return_data = true
    expression  = "SELECT MAX(ResourceCount) FROM \"AWS/Usage\" WHERE Service = '${each.value.usage_metric.service}' AND Resource = '${each.value.usage_metric.resource}' AND Class = '${each.value.usage_metric.class}' AND Type = 'Resource'"
  }
}

# Same alarm name, so the one already deployed is renamed rather than replaced.
moved {
  from = aws_cloudwatch_metric_alarm.quota_usage["vpc_interface_endpoints"]
  to   = aws_cloudwatch_metric_alarm.quota_usage_per_resource["vpc_interface_endpoints"]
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
