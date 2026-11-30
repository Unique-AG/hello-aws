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

# Chatbot requires a role even where the channel only reads notifications.
# This one carries no permissions, and the guardrail below denies anything a
# future change might add to it.
resource "aws_iam_role" "chatbot" {
  count = local.slack_alerts_enabled ? 1 : 0

  name               = "iam-${module.naming.id}-chatbot"
  assume_role_policy = data.aws_iam_policy_document.chatbot_assume.json

  tags = {
    Name    = "iam-${module.naming.id}-chatbot"
    Purpose = "alert-routing"
  }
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
  # The channel is here to be read, not typed into.
  guardrail_policy_arns       = ["arn:aws:iam::aws:policy/AWSDenyAll"]
  user_authorization_required = true

  tags = {
    Name    = "${module.naming.id}-alerts"
    Purpose = "alert-routing"
  }
}
