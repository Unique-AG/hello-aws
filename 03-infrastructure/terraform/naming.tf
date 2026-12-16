module "naming" {
  source = "../../modules/naming"

  org             = var.org
  org_moniker     = var.org_moniker
  product         = var.product
  product_moniker = var.product_moniker
  layer           = "infrastructure"
  environment     = var.environment


  marketplace_partner_account_id = var.marketplace_partner_account_id
  aws_account_id                 = coalesce(var.aws_account_id, data.aws_caller_identity.current.account_id)
  aws_region                     = var.aws_region
  semantic_version               = var.semantic_version

  org_domain     = var.org_domain
  data_residency = var.data_residency
  pipeline       = var.pipeline
}
