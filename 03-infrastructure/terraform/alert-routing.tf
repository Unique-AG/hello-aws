#######################################
# Where the alerts go
#######################################
# The alarms publish to the alerts topic; this is what carries the topic into
# Slack. Both values are empty until someone has authorised the workspace in
# the Chatbot console, which is a one-off interactive step and the only part
# of this that cannot be declared.

locals {
  slack_alerts_enabled = var.slack_workspace_id != "" && var.slack_alert_channel_id != ""
}

data "aws_iam_policy_document" "chatbot_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["chatbot.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

# Chatbot reads the alarm behind a notification to render it, so a channel
# with no CloudWatch read loses the chart and the alarm history. Named actions
# rather than Describe*/Get*/List*, which would carry every dashboard and tag.
data "aws_iam_policy_document" "chatbot_notifications" {
  #checkov:skip=CKV_AWS_356: see docs/security-baseline.md

  # Scoped "*" because both reads return nothing for a composite alarm
  # otherwise, and the alarm that notifies this channel is composite.
  statement {
    sid    = "ReadTheAlarmBehindANotification"
    effect = "Allow"
    actions = [
      "cloudwatch:DescribeAlarmHistory",
      "cloudwatch:DescribeAlarms",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "ReadTheMetricBehindAnAlarm"
    effect = "Allow"
    actions = [
      "cloudwatch:DescribeAlarmsForMetric",
      "cloudwatch:GetMetricData",
      "cloudwatch:GetMetricStatistics",
      "cloudwatch:GetMetricWidgetImage",
      "cloudwatch:ListMetrics",
    ]
    # None of these admits a resource-level scope.
    resources = ["*"]
  }
}

resource "aws_iam_policy" "chatbot_notifications" {
  count = local.slack_alerts_enabled ? 1 : 0

  name        = "iam-${module.naming.id}-chatbot-notifications"
  description = "The CloudWatch reads Chatbot needs to render an alarm notification, and nothing else."
  policy      = data.aws_iam_policy_document.chatbot_notifications.json

  tags = {
    Name    = "iam-${module.naming.id}-chatbot-notifications"
    Purpose = "alert-routing"
  }
}

resource "aws_iam_role" "chatbot" {
  count = local.slack_alerts_enabled ? 1 : 0

  name = "iam-${module.naming.id}-chatbot"

  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.chatbot_assume.json

  tags = {
    Name    = "iam-${module.naming.id}-chatbot"
    Purpose = "alert-routing"
  }
}

resource "aws_iam_role_policy_attachment" "chatbot_notifications" {
  count = local.slack_alerts_enabled ? 1 : 0

  role       = aws_iam_role.chatbot[0].name
  policy_arn = aws_iam_policy.chatbot_notifications[0].arn
}

resource "aws_chatbot_slack_channel_configuration" "alerts" {
  count = local.slack_alerts_enabled ? 1 : 0

  configuration_name = "${module.naming.id}-alerts"
  slack_team_id      = var.slack_workspace_id
  slack_channel_id   = var.slack_alert_channel_id
  iam_role_arn       = aws_iam_role.chatbot[0].arn
  sns_topic_arns     = [aws_sns_topic.alerts.arn]
  logging_level      = "ERROR"

  # Without this the channel is granted AdministratorAccess by default, which
  # would make anyone who can post in it an administrator of this account.
  # The guardrail caps Chatbot itself as well as the channel, so it has to
  # allow the reads above rather than deny everything.
  guardrail_policy_arns       = [aws_iam_policy.chatbot_notifications[0].arn]
  user_authorization_required = true

  tags = {
    Name    = "${module.naming.id}-alerts"
    Purpose = "alert-routing"
  }
}
