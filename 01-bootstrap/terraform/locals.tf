locals {
  s3_bucket_name                = "${module.naming.s3_bucket_prefix}-tfstate"
  kms_key_alias                 = "alias/kms-${module.naming.id}-tfstate"
  github_actions_role_name      = "${module.naming.iam_role_prefix}-github-actions"
  github_actions_plan_role_name = "${module.naming.iam_role_prefix}-github-actions-plan"
  # A customer managed policy caps at 6,144 characters, and all inline
  # policies on a role share one 10,240 budget, so the sets are chunked and
  # attached as managed policies.
  pipeline_read_chunks  = chunklist(local.pipeline_read_actions, 100)
  pipeline_write_chunks = chunklist(local.pipeline_write_actions, 100)

  tags = module.naming.tags
}
