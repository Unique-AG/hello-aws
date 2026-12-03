#######################################
# EFS — Shared Storage for Docling Models
#######################################
#
# EFS provides ReadWriteMany (RWX) access for the ingestor pods,
# enabling horizontal scaling with KEDA while sharing the Docling
# model cache across replicas.
#
# Architecture:
#   - Single EFS file system with one access point (POSIX uid/gid 1000)
#   - Mount targets in each private subnet
#   - TLS in transit via efs-utils (mountOptions: [tls] in K8s PV)
#   - Elastic throughput to handle burst model reads on cold start
#######################################

# No prevent_destroy: this EFS only holds a regenerable Docling model cache,
# so it must be destroyable for sandbox teardown.
resource "aws_efs_file_system" "docling_models" {
  encrypted        = true
  kms_key_id       = aws_kms_key.general.arn
  throughput_mode  = "elastic"
  performance_mode = "generalPurpose"

  tags = merge(module.naming.tags, {
    Name                  = "efs-${module.naming.id}-docling-models"
    Purpose               = "docling-models"
    "data:Classification" = var.data_classification
  })
}

#######################################
# Security Group — NFS access from cluster workloads
#######################################

resource "aws_security_group" "efs" {
  name        = "${module.naming.id}-efs"
  description = "Security group for EFS mount targets"
  vpc_id      = aws_vpc.main.id

  tags = merge(module.naming.tags, {
    Name = "sg-${module.naming.id}-efs"
  })

  lifecycle {
    create_before_destroy = true
  }
}

# The ingestor pods are the only client, and every node and pod ENI carries the
# workload group. Naming it also covers the secondary pod CIDR, which the primary
# CIDR this replaces did not -- unlike the bastion and NLB rules, which do.
resource "aws_vpc_security_group_ingress_rule" "efs_from_workloads" {
  security_group_id            = aws_security_group.efs.id
  description                  = "NFS from in-VPC workloads"
  from_port                    = 2049
  to_port                      = 2049
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.workload.id
}

#######################################
# Mount Targets — one per private subnet
#######################################

resource "aws_efs_mount_target" "docling_models" {
  count = length(aws_subnet.private)

  file_system_id  = aws_efs_file_system.docling_models.id
  subnet_id       = aws_subnet.private[count.index].id
  security_groups = [aws_security_group.efs.id]
}

# Access points are created dynamically by the EFS CSI driver
# via the efs-sc StorageClass (provisioningMode: efs-ap)
