provider "aws" {
  region              = var.aws_region
  allowed_account_ids = var.aws_account_id != null ? [var.aws_account_id] : null

  default_tags {
    tags = local.tags
  }
}

# Required for CloudFront VPC Origin RAM sharing (global resources must use us-east-1)
provider "aws" {
  alias               = "us_east_1"
  region              = "us-east-1"
  allowed_account_ids = var.aws_account_id != null ? [var.aws_account_id] : null

  default_tags {
    tags = local.tags
  }
}

# The Region this one recovers into (CA 16.3). Unpaired, this aliases the home
# Region and nothing is declared against it.
#
# Removing it is two applies: drop the resources that use it first, because
# Terraform needs the configuration to destroy what it created.
provider "aws" {
  alias               = "recovery"
  region              = coalesce(local.recovery_region, var.aws_region)
  allowed_account_ids = var.aws_account_id != null ? [var.aws_account_id] : null

  default_tags {
    tags = local.tags
  }
}
