#######################################
# In-transit encryption between instances (CA 8.4, AWS-DAT-21)
#######################################
# Nitro is not the test. m6g is a Nitro instance that cannot encrypt traffic
# to another instance, and m6i, a generation older than the Karpenter pools
# allow, can. The capability is per instance type, so it is read from the API
# rather than inferred from the family, the generation or the hypervisor.
#
# Karpenter's own pools are constrained in 06-applications. This covers the
# instances this layer launches directly: the managed node groups and, where
# Conduct runs sandboxes on peer pods, the pod VM.

locals {
  encryption_governed_instance_types = toset(concat(
    flatten([for pool in var.eks_node_groups : pool.instance_types]),
    local.podvm_count > 0 ? [var.podvm_instance_type] : [],
  ))
}

data "aws_ec2_instance_type" "governed" {
  for_each = local.encryption_governed_instance_types

  instance_type = each.key
}
