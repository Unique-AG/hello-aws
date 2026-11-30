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

# The Region this one recovers into (CA 16.3). Where the installation has no
# pair this aliases the home Region, and the resources below become a second
# declaration of what is already true rather than anything new.
provider "aws" {
  alias               = "recovery"
  region              = coalesce(local.recovery_region, var.aws_region)
  allowed_account_ids = var.aws_account_id != null ? [var.aws_account_id] : null

  default_tags {
    tags = local.tags
  }
}
