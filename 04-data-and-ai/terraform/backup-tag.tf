#######################################
# What the estate's backup policies select on (CA 16.2, AWS-RES-05/RES-06)
#######################################
# The policies live in the landing zone and choose their resources by tag, so
# a store that does not carry this one is simply never backed up. Nothing here
# performs a backup; this only makes the store eligible.

variable "backup_frequency" {
  description = "Value of the uq-backup tag on this layer's stores of record. The estate's backup policies select on it, so the frequency is theirs to honour, not this layer's to implement. Changing it here changes which policy picks the store up."
  type        = string
  default     = "12h"

  validation {
    # A value no policy selects reads as a backed-up store and is not one, so
    # the list is the policies', not a free-text field.
    condition     = contains(["12h"], var.backup_frequency)
    error_message = "backup_frequency must be a value the estate's backup policies select; today that is 12h."
  }
}

locals {
  # One source, so a store cannot be given a frequency the others are not.
  backup_tag = { "uq-backup" = var.backup_frequency }
}
