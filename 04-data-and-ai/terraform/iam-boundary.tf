#######################################
# Permissions boundary on the roles this layer creates (CA 6.1, AWS-IAM-18)
#######################################
# The ceiling is an estate-wide policy, created in every member account by the
# landing zone. Naming it here would put an estate identifier in a public
# repository, so the installation passes the ARN in and the default is none.

variable "permissions_boundary_arn" {
  description = "ARN of the estate permissions boundary to attach to every role this layer creates. Empty attaches none, which is the right answer only where the landing zone has not yet created the policy. The ARN is installation-specific; set it in the private tfvars, not here. Setting it is one-way: the boundary denies its own removal, so emptying this again fails the apply."
  type        = string
  default     = ""

  validation {
    condition     = var.permissions_boundary_arn == "" || can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:policy/", var.permissions_boundary_arn))
    error_message = "permissions_boundary_arn must be an IAM policy ARN, or empty to attach none."
  }
}

locals {
  # Terraform omits the argument on null; an empty string would be rejected.
  permissions_boundary = var.permissions_boundary_arn != "" ? var.permissions_boundary_arn : null
}
