# Cluster access for the Identity Center engineering roles.
#
# The roles are created by the governance layer in another repository, and the
# suffix Identity Center gives each one is not known here, so they are looked
# up rather than named. An account that carries none of them simply gets no
# entries; ProductEngineer, for one, exists only in Global installations. The
# check below separates that case from a profile name that matches nothing.

locals {
  # Permission set -> the Kubernetes group that 06-applications binds.
  pim_profiles = {
    InfrastructureEngineer = "aws-pim:infrastructure-engineer"
    PlatformEngineer       = "aws-pim:platform-engineer"
    ProductEngineer        = "aws-pim:product-engineer"
  }

  # Only where the lookup found exactly one role. Two matches would mean the
  # regex caught a permission set it was not meant to, and guessing between
  # them is worse than leaving the profile without an entry.
  pim_role_arns = {
    for name, _ in local.pim_profiles :
    name => one(data.aws_iam_roles.pim[name].arns)
    if length(data.aws_iam_roles.pim[name].arns) == 1
  }
}

data "aws_iam_roles" "pim" {
  for_each = local.pim_profiles

  name_regex  = "^AWSReservedSSO_${each.key}_[0-9a-f]+$"
  path_prefix = "/aws-reserved/sso.amazonaws.com/"
}

# Every Identity Center role in the account, so the check can tell "this
# account has no such roles" from "the profile names match none of them".
data "aws_iam_roles" "sso" {
  path_prefix = "/aws-reserved/sso.amazonaws.com/"
}

# Without this the two cases are one code path: no match means no entry, an
# empty plan and a green apply, and nobody holds the access they were granted.
check "pim_profiles_match_an_identity_center_role" {
  assert {
    condition = length(local.pim_role_arns) > 0 || length(data.aws_iam_roles.sso.names) == 0
    # The names are deliberately counted and not printed: this repository is
    # public and so are its CI logs.
    error_message = format(
      "No cluster access entry was created, but this account carries %d Identity Center role(s) that no pim_profiles key (%s) matches. Compare those keys against the permission set names with: aws iam list-roles --path-prefix /aws-reserved/sso.amazonaws.com/",
      length(data.aws_iam_roles.sso.names),
      join(", ", sort(keys(local.pim_profiles))),
    )
  }
}

# The ARN keeps its path. Access entries accept one; it is the aws-auth
# ConfigMap that cannot, and that restriction is often quoted as if it applied
# to both.
resource "aws_eks_access_entry" "pim" {
  for_each = local.pim_role_arns

  cluster_name  = aws_eks_cluster.main.name
  principal_arn = each.value
  # No access policy association on purpose: these profiles are authorised by
  # the ClusterRoles in 06-applications, not by an AWS managed policy. EKS does
  # not check that the group exists, so an entry whose RBAC has not been
  # applied yet grants nothing rather than failing.
  kubernetes_groups = [local.pim_profiles[each.key]]
  type              = "STANDARD"

  tags = {
    Name = "${module.naming.id}-${lower(each.key)}-access"
  }
}

# A session document with the destination fixed.
#
# AWS-StartPortForwardingSessionToRemoteHost takes the host as a parameter, so
# anyone who may start it may reach anything the management server can, and the
# Aurora security group admits that server on 5432. Here the host and the
# remote port are properties rather than parameters, so a caller can set only
# the local port. Grant StartSession on this document instead of on the AWS one.
resource "aws_ssm_document" "eks_api_tunnel" {
  name            = "${module.naming.id}-eks-api-tunnel"
  document_type   = "Session"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "1.0"
    description   = "Forward a local port to this cluster's API endpoint. The destination is fixed by the document."
    sessionType   = "Port"
    parameters = {
      localPortNumber = {
        type           = "String"
        description    = "The port on the caller's own machine."
        allowedPattern = "^([0-9]{4,5})$"
        default        = "6443"
      }
    }
    properties = {
      type = "LocalPortForwarding"
      # The endpoint's hostname, not an ENI address: the addresses change when
      # the cluster replaces an interface, and the name resolves in the VPC.
      host            = replace(aws_eks_cluster.main.endpoint, "https://", "")
      portNumber      = "443"
      localPortNumber = "{{ localPortNumber }}"
    }
  })

  tags = {
    Name = "${module.naming.id}-eks-api-tunnel"
  }
}
