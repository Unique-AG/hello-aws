# 03-infrastructure Layer

## Overview

The infrastructure layer provides the foundational networking and compute infrastructure including VPC, subnets, NAT Gateways, VPC endpoints, KMS keys, Secrets Manager, monitoring alarms, an optional management server, and the ingress load balancing stack (NLB + ALB + CloudFront VPC Origin). This layer establishes the network foundation that all other layers depend on.

## Design Rationale

### Network Architecture

The infrastructure layer implements a **four-tier subnet architecture** following AWS best practices, with right-sized CIDRs per role:

- **Public Subnets** (`/28`, 16 IPs): Host NAT Gateways only
  - Minimal footprint — no workloads, no public IPs on launch
  - EKS load balancers are internal and use private subnets

- **Private Subnets** (`/22`, 1024 IPs): Host workloads (EKS nodes, compute, AI services, monitoring)
  - Outbound internet access via NAT Gateway
  - Network segmentation via Security Groups and NACLs
  - Tagged for EKS cluster discovery (`kubernetes.io/cluster/<name>` and `kubernetes.io/role/internal-elb`)

- **Isolated Subnets** (`/26`, 64 IPs): Host databases (RDS, ElastiCache)
  - No internet access (no NAT Gateway route)
  - Maximum security for data stores
  - Direct access only from private subnets via security groups

- **GitHub Runner Subnets** (`/26`, 64 IPs): Host self-hosted GitHub Actions runners
  - Conditional on `enable_github_runners`
  - Associated with private route tables only when NAT Gateway is enabled

An optional **secondary CIDR** (`100.64.0.0/20`, RFC 6598) can be enabled for EKS pod networking, keeping pod IPs separate from node IPs.

### CIDR Allocation

Subnet sizes are computed dynamically from the VPC prefix length so the layout is portable across VPC sizes (default `/19`):

| Subnet   | Size | IPs   | `cidrsubnet` start | Example (10.1.0.0/19)        |
|----------|------|-------|---------------------|------------------------------|
| Private  | /22  | 1024  | 0                   | 10.1.0.0, 10.1.4.0, 10.1.8.0 |
| Public   | /28  | 16    | 192                 | 10.1.12.0, 10.1.12.16, 10.1.12.32 |
| Isolated | /26  | 64    | 64                  | 10.1.16.0, 10.1.16.64, 10.1.16.128 |
| Runners  | /26  | 64    | 80                  | 10.1.20.0, 10.1.20.64, 10.1.20.128 |

All ranges are verified non-overlapping. The `newbits` values are derived as `desired_prefix - vpc_prefix_length`, so changing the VPC CIDR size preserves subnet sizes automatically.

### VPC Flow Logs

All VPC traffic is captured via Flow Logs sent to a dedicated CloudWatch Log Group (`/vpc-flow-logs`), encrypted with the CloudWatch Logs KMS key. Aggregation interval is 60 seconds for near-real-time visibility.

### Default Security Group

The VPC default security group is locked down with **no ingress or egress rules** (deny all), tagged `DO-NOT-USE`, preventing accidental use.

### VPC Endpoints

VPC endpoints provide **private connectivity** to AWS services without internet access:

- **Gateway Endpoints**: S3 (free, with a policy scoped by resource to the Terraform state bucket, the application-data, ai-data and observability buckets, the ECR layer bucket, and the Amazon Linux package repositories)
- **Interface Endpoints** (18): SSM, SSM Messages, EC2 Messages, Secrets Manager, ECR API, ECR DKR, CloudWatch Logs, CloudWatch Metrics, Prometheus, Bedrock, Bedrock Runtime, Bedrock AgentCore, Bedrock AgentCore Gateway, STS, KMS, EC2, EKS, EKS Auth
- **Private Access**: All AWS service access stays within the VPC
- **Endpoint policies**: every interface endpoint limits callers to principals in this account, or in the organization when `vpc_endpoint_policy_org_id` is set. Without a policy an endpoint admits anything that can reach it, so `scripts/check-endpoint-policies.py` fails the build if one is missing.

The S3 gateway endpoint is associated with all route tables (public, private, and isolated) regardless of NAT Gateway status.

### Management Server

An optional EC2 management server provides:

- **Secure Access**: Via AWS Systems Manager Session Manager (no SSH keys required)
- **VPC-Only Egress**: Security group restricts all outbound to VPC CIDR only — no internet egress
- **Golden AMI**: User-data stripped to hostname-only; all tools (kubectl, helm, terraform, eksctl, gh, docker) must be pre-baked into the AMI
- **Scoped IAM**: EKS access restricted to clusters matching this product's naming pattern (`<naming-id>-*`)

### Monitoring and Alerting

- **SNS Topic**: Encrypted with general KMS key, supports email subscriptions via `alert_email_endpoints`
- **NAT Gateway Alarms**: `ErrorPortAllocation` and `PacketsDropCount` per gateway, wired to SNS
- **Production network floor**: variable validation refuses a production plan with `single_nat_gateway = true` or `availability_zone_count` below 3

### Ingress NLB, ALB, and CloudFront VPC Origin

The infrastructure layer manages the full ingress load balancing stack, keeping networking resources independent of EKS:

- **Ingress NLB**: Internal Network Load Balancer with IP-type target groups (TCP ports 80 and 443). The AWS Load Balancer Controller (deployed in the applications layer) registers ingress controller pod IPs via `TargetGroupBinding` CRDs — no manual target registration needed.
- **CloudFront ALB**: Internal Application Load Balancer for CloudFront VPC Origin. Receives HTTPS traffic from CloudFront and forwards to the Ingress NLB. The security group admits CloudFront's service security group when `alb_ingress_from_cloudfront_service_sg` is set, and the managed prefix list otherwise.
- **ACM Certificate**: Wildcard certificate for the internal ALB (e.g., `*.sbx.example.com`), used for TLS termination.
- **CloudFront VPC Origin**: Created from the internal ALB, shared with the connectivity account via AWS RAM for CloudFront distribution configuration.

Architecture: `CloudFront → ALB (with SGs, TLS terminated) → Ingress NLB (TCP) → Ingress controller pods (via TargetGroupBinding)`

WebSocket uses the same path. CloudFront supports WebSocket over a VPC origin, so no public load balancer is involved.

#### Migrating from the public WebSocket ALB

Earlier revisions of this layer created a second, internet-facing ALB and the
distribution reached it as a standard origin for `chat/graphql*`. An existing
deployment on that model still has such an origin, and applying this layer
removes the load balancer behind it. Do these in order, or WebSocket breaks:

1. **In the connectivity account, first.** Unset `websocket_origin_domain` for
   the tenant. That drops the bypass origin and its `chat/graphql*` behaviour,
   and the path falls through to the default behaviour, which is identical
   except that it targets the VPC origin. Apply it there before this layer.
2. **Check the distribution.** It must list `internal-alb-origin` as its only
   origin and carry no ordered cache behaviours, with status `Deployed`.
3. **Verify WebSocket**, by opening a chat in the browser and confirming an
   answer comes back. A `401` from the gateway is the good sign: the request
   crossed the whole path and was only unauthenticated. A `502` or `504` says
   the response did not arrive, not where it was lost — `502` also follows an
   origin certificate whose subject does not match the hostname, and `504` a
   backend that is merely slow. Check ALB target health and the ingress
   controller before concluding the origin link is at fault.
4. **Then apply this layer.**

Rollback narrows once step 4 runs. Until then, restoring
`websocket_origin_domain` puts WebSocket back on the public origin in minutes.
Afterwards the public path no longer exists in this repository, and restoring
it means recreating the load balancer and repointing the origin.

#### The VPC origin id is a cross-account contract

The distribution lives in the connectivity account and references the VPC origin
by id (`vo_…`). That id is the only coupling between the two accounts, and
nothing in CloudFront re-points it automatically: AWS RAM can share a VPC origin
but not a distribution, and the consuming account gets read-only access to what
is shared.

What that means in practice:

- **Tearing down 04/05/06 and redeploying needs no access to the connectivity
  account.** The origin and its ALB live here, untouched by those layers.
- **Replacing the ALB within this layer is also safe.** `arn` on
  `aws_cloudfront_vpc_origin` is not `ForceNew`, so Terraform updates the origin
  in place and the id survives.
- **Destroying this layer breaks the edge.** A rebuild mints a new id, the
  distribution keeps pointing at the old one, and the symptom is a 504 at the
  edge while every target in this account looks healthy. `scripts/destroy.sh`
  refuses to destroy this layer while a VPC origin in the region is shared;
  override with `ALLOW_EDGE_TEARDOWN=true` once the connectivity side is ready
  to take a new id.
- **A region move always needs the connectivity account.** A VPC origin points
  at a load balancer in its own region, so a new region means a new origin and a
  distribution update. Treat a region move as a coordinated change, not a
  redeploy.


### Transit Gateway (Optional)

When a `transit_gateway_id` is provided (shared via AWS RAM from a connectivity account), the VPC is attached to the Transit Gateway for hub-and-spoke network connectivity:

- **VPC Attachment**: Private subnets, DNS support enabled
- **Cross-Account IAM Role**: Optional read-only role (`enable_connectivity_account_role`) allows the connectivity account to discover VPCs, subnets, EKS clusters, and load balancers for Transit Gateway routing and CloudFront setup

## Resources

### VPC and Networking

- **VPC**: Main VPC with DNS support, optional secondary CIDR for EKS pods
- **Default Security Group**: Locked down (deny all)
- **VPC Flow Logs**: CloudWatch-backed, 60s aggregation, KMS-encrypted
- **Internet Gateway**: Provides internet access for NAT Gateways
- **NAT Gateways**: Configurable — one per AZ, or single in sbx and dev only
- **Subnets**: Right-sized per tier (public /28, private /22, isolated /26, runners /26)
- **Route Tables**: Always created for all tiers; NAT route added conditionally

### VPC Endpoints

- **Interface Endpoints**: see the list under [VPC Endpoints](#vpc-endpoints) above — kept in one place so the two cannot drift apart
- **Gateway Endpoints**: S3 (policy scoped by resource to the Terraform state bucket, the application-data, ai-data and observability buckets, the ECR layer bucket, and the Amazon Linux package repositories)
- **Security Group**: Restricted ingress/egress to VPC CIDR

### KMS Keys

- **General Purpose Key**: EKS, EBS, S3, RDS, ElastiCache, ECR, SNS (with `kms:CreateGrant` for EC2, Auto Scaling, and RDS)
- **Secrets Manager Key**: Secrets Manager + ECR Pull Through Cache
- **CloudWatch Logs Key**: CloudWatch Log Groups
- **Prometheus Key** (optional): Managed Prometheus workspace

### EBS Encryption

- **EBS Encryption by Default**: Enabled account-wide
- **Default KMS Key**: Set to general purpose key

### Secrets Manager

- **KMS Key**: Dedicated encryption key for Secrets Manager (used by downstream layers)
- **VPC Endpoint**: Private access to Secrets Manager from private subnets

### Management Server (Optional)

- **EC2 Instance**: Pre-baked golden AMI (Amazon Linux 2023 base fallback)
- **IAM Role**: SSM access + scoped EKS cluster access
- **Security Group**: VPC-only ingress and egress (no internet)
- **IMDSv2**: Enforced for enhanced security

### Monitoring

- **Infrastructure Log Group**: Centralized logging, 365-day retention (except sandbox)
- **VPC Flow Log Group**: Dedicated, retention matches `cloudwatch_log_retention_days`
- **SNS Topic**: KMS-encrypted alerts topic
- **CloudWatch Alarms**: NAT Gateway port allocation errors and packet drops

### Ingress NLB

- **Security Group**: Inbound HTTP/HTTPS from the CloudFront ALB (SG-scoped rules), outbound to EKS pods (primary + secondary CIDR when enabled)
- **Network Load Balancer**: Internal, cross-zone enabled, private subnets
- **Target Groups**: HTTP (port 80) and HTTPS (port 443), IP target type, TCP protocol
- **Listeners**: Port 80 → HTTP target group, port 443 → HTTPS target group

**Why cross-zone is on.** The NLB's targets are the Kong gateway pods, bound to
the target groups by the `TargetGroupBinding` resources in
`06-applications/<env>/value-overlays/kong/`. Their zone spread is
`whenUnsatisfiable: ScheduleAnyway`, which is a preference rather than a
guarantee, so both gateway pods can sit in one zone. With cross-zone off an NLB
node serves only the targets in its own zone, so a node in a zone holding none
would fail the ALB's health check and leave rotation after two 30-second
intervals. Cross-zone instead carries inter-AZ data transfer charges on what it
moves between zones.

Turning it off is therefore sequenced behind *verified healthy* targets in every
zone the NLB has a node in. A `DoNotSchedule` spread on the gateway is part of
that and not the whole of it: a constraint cannot put a pod in a zone with no
eligible node, and a scheduled pod is not yet a passing one. The product
workloads' own missing spread constraint
(`06-applications/scheduling-exceptions.yaml`) is a separate zonal-resilience
requirement and the one that gates zonal autoshift; it does not decide whether
an NLB node has targets.

### Recovery Region pairing

`recovery-pairing.yaml` at the repository root holds the Region each installation
recovers into (CA 16.3). The layer reads it into `local.recovery_pairs` and exposes
`local.recovery_region` as an output, so the pairing is versioned with the blueprint
rather than living only in the runbook.

A pair written in both directions is reciprocal; written once it is one-way.
Switzerland, the United Kingdom and Singapore are `null` — single-Region unless a
customer opts in, because moving data across those borders is their decision.

A Region absent from the table **fails the plan**, via a precondition on the output
rather than a `check` block, which would only warn.

### ALB for CloudFront

- **CloudFront ALB**: Internal, HTTPS ingress only. The security group admits CloudFront's service security group when `alb_ingress_from_cloudfront_service_sg` is set, which admits only distributions reaching this VPC origin; otherwise it admits the CloudFront managed prefix list, which is every CloudFront edge address. CloudFront creates that group with the VPC origin, so a first apply uses the prefix list. The sandbox sets the flag true because its origin exists; rebuilding that environment from nothing needs one apply with it false.
- **Target Group**: Forwards to Ingress NLB IPs (read from the NLB's ENIs), HTTP port 80
- **Health check**: `GET /` with matcher `200-404`. The ingress gateway answers `404`
  to an unrouted path, so 404 is the healthy response here and narrowing the matcher
  would fail every target. A stricter check needs a route that returns 200 first.
- **HTTPS Listener**: TLS 1.3 policy, ACM wildcard certificate. There is no port 80 listener: the VPC origin is `https-only`, so CloudFront never reaches the ALB on HTTP.
- **ACM Certificate**: DNS-validated wildcard certificate for the environment domain

### CloudFront VPC Origin

- **VPC Origin**: Points to the internal CloudFront ALB, HTTPS-only origin protocol
- **AWS RAM Share**: Shares VPC Origin with connectivity account (us-east-1, as CloudFront is global)
- **Principal Association**: Connectivity account receives RAM invitation

### Transit Gateway (Optional)

- **VPC Attachment**: Connects to Transit Gateway shared via AWS RAM, private subnets, DNS support enabled
- **Cross-Account IAM Role**: Read-only for connectivity account (EC2 describe, EKS describe, ELB describe)

### GitHub Runners (Optional)

- **Subnets**: /26 per AZ, non-overlapping with other tiers
- **Security Group**: HTTPS outbound to internet + VPC endpoints
- **IAM Role**: Prepared for CodeBuild-based runners (resource provisioned separately)
- **Route Table Guard**: Association only created when NAT Gateway is enabled

## Security Principles

### Network Security

- **VPC Flow Logs**: All traffic captured for audit and incident response
- **Default SG Locked**: No accidental use of default security group
- **Private Subnets**: Workloads in private subnets (no public IPs)
- **Isolated Subnets**: Databases with no internet access
- **VPC-Only Management Server**: No internet egress from jump server
- **S3 Endpoint Policy**: Scoped by resource to the Terraform state bucket, the application-data, ai-data and observability buckets, the ECR layer bucket, and the Amazon Linux package repositories

### Encryption

- **KMS Keys**: Customer-managed keys for all encryption
- **EBS Encryption by Default**: All new volumes automatically encrypted
- **KMS CreateGrant**: EC2 and RDS can create grants (conditioned on `kms:GrantIsForAWSResource`)
- **Secrets Manager**: Dedicated KMS key
- **CloudWatch Logs**: All log groups encrypted at rest
- **SNS Topic**: Encrypted with general KMS key

### Access Control

- **Provider Guard**: `allowed_account_ids` prevents cross-account mistakes
- **Scoped IAM**: Management server EKS access restricted to product clusters
- **VPC Endpoints**: Private access to AWS services
- **IMDSv2**: Enforced on all EC2 instances

### Audit and Compliance

- **VPC Flow Logs**: Always enabled, 60s aggregation
- **CloudWatch Logs**: All infrastructure operations logged
- **365-Day Retention**: Enforced for non-sandbox environments
- **Terraform Version**: Pinned to `>= 1.10.0` (native S3 locking)
- **AWS Provider**: Pinned to `~> 5.100`

## Well-Architected Framework

### Operational Excellence

- **Automated Deployment**: Infrastructure defined as code
- **Monitoring**: CloudWatch alarms for NAT Gateway health, SNS alerting
- **VPC Flow Logs**: Near-real-time network visibility
- **Golden AMI**: Repeatable, auditable management server builds

### Security

- **Network Isolation**: Four-tier subnet architecture with right-sized CIDRs
- **Encryption**: All data encrypted at rest (KMS) and in transit (TLS via endpoints)
- **Default Deny**: Default SG locked, VPC-only management server egress
- **Provider Guard**: `allowed_account_ids` prevents cross-account deployment
- **Scoped IAM**: Least privilege for all roles

### Reliability

- **Multi-AZ Deployment**: Subnets and NAT Gateways across availability zones
- **Production network floor**: a production plan is refused with a single NAT Gateway, or with fewer than three Availability Zones
- **Always-On Route Tables**: Private route tables created unconditionally
- **Monitoring Alarms**: NAT Gateway health alerts via SNS

### Performance Efficiency

- **VPC Endpoints**: Private connectivity reduces latency
- **Right-Sized Subnets**: CIDRs matched to actual requirements
- **Secondary CIDR**: Optional dedicated IP range for EKS pod networking
- **EBS Optimization**: Enabled on management server

### Cost Optimization

- **Right-Sized VPC**: `/19` (8,192 IPs) instead of `/16` (65,536 IPs)
- **Right-Sized Subnets**: /28 public, /22 private, /26 isolated/runners
- **Gateway Endpoints**: Free S3 access, scoped by resource to the Terraform state bucket, the application-data, ai-data and observability buckets, the ECR layer bucket, and the Amazon Linux package repositories
- **Single NAT Option**: Available for non-production environments
- **Configurable Retention**: Shorter log retention for sandbox

## Deployment

### Prerequisites

1. Bootstrap layer must be deployed first
2. Governance layer should be deployed (optional but recommended)
3. `common.auto.tfvars` configured at repository root
4. Environment-specific configuration in `environments/{env}/00-config.auto.tfvars`

### Configuration

Key configuration options:

```hcl
# VPC Configuration
vpc_cidr              = "10.1.0.0/19"
enable_secondary_cidr = true  # 100.64.0.0/20 for EKS pods

# NAT Gateway
enable_nat_gateway = true
single_nat_gateway = true  # sbx and dev only; a production plan is refused

# Management Server
enable_management_server        = true
management_server_ami           = ""      # Use golden AMI ID here
management_server_instance_type = "t3.medium"

# GitHub Runners
enable_github_runners = true

# Monitoring
alert_email_endpoints = ["ops@example.com"]

# VPC Endpoints
enable_ssm_endpoints            = true
enable_secrets_manager_endpoint = true
enable_bedrock_endpoint         = true
# AgentCore data plane + gateway endpoints (default true)
enable_agentcore_endpoint       = true

# These values come from your landing zone or connectivity account

# Ingress NLB + ALB + CloudFront VPC Origin
# enable_ingress_nlb defaults to true — NLB is created with infrastructure
alb_deletion_protection         = false        # Disable for sbx teardown
enable_cloudfront_vpc_origin    = true
internal_alb_certificate_domain = "*.sbx.example.com"
connectivity_account_id         = "198666613175"
```


### Deployment Steps

```bash
./scripts/deploy.sh infrastructure <environment>
```

**Environments**: `dev`, `test`, `prod`, `sbx`

**Options**:
- `--auto-approve`: Skip interactive confirmation
- `--skip-plan`: Skip the plan step and apply directly

### Post-Deployment

After deployment:

1. Verify VPC and subnets are created correctly
2. Test VPC endpoint connectivity (e.g., SSM, Secrets Manager)
3. Verify VPC Flow Logs are delivering to CloudWatch
4. Check NAT Gateway alarms are in OK state

## Outputs

### VPC
- `vpc_id`, `vpc_cidr_block`, `vpc_arn`
- `vpc_flow_log_id`, `vpc_flow_log_group_name`

### Subnets
- `public_subnet_ids`, `public_subnet_cidrs`
- `private_subnet_ids`, `private_subnet_cidrs`
- `isolated_subnet_ids`, `isolated_subnet_cidrs`

### Networking
- `internet_gateway_id`
- `nat_gateway_ids`, `nat_gateway_public_ips`
- `public_route_table_id`, `private_route_table_ids`, `isolated_route_table_ids`
- `availability_zones`, `aws_region`, `aws_account_id`

### VPC Endpoints
- `s3_gateway_endpoint_id`, `kms_endpoint_id`, `secrets_manager_endpoint_id`
- `ecr_api_endpoint_id`, `ecr_dkr_endpoint_id`
- `cloudwatch_logs_endpoint_id`, `cloudwatch_metrics_endpoint_id`
- `prometheus_endpoint_id`, `bedrock_endpoint_id`, `bedrock_runtime_endpoint_id`
- `sts_endpoint_id`, `ec2_endpoint_id`
- `ssm_endpoint_id`, `ssm_messages_endpoint_id`, `ec2_messages_endpoint_id`
- `vpc_endpoints_security_group_id`

### KMS
- `kms_key_general_arn`, `kms_key_general_id`
- `kms_key_secrets_manager_arn`, `kms_key_secrets_manager_id`
- `kms_key_cloudwatch_logs_arn`, `kms_key_cloudwatch_logs_id`
- `kms_key_prometheus_arn`, `kms_key_prometheus_id`

### Monitoring
- `sns_topic_alerts_arn`
- `cloudwatch_log_group_infrastructure_name`, `cloudwatch_log_group_infrastructure_arn`

### Management Server
- `management_server_instance_id`, `management_server_private_ip`, `management_server_public_ip`
- `management_server_security_group_id`
- `ssm_instance_profile_arn`, `ssm_instance_profile_name`, `ssm_instance_role_arn`

### Transit Gateway
- `transit_gateway_attachment_id`, `transit_gateway_attachment_arn`
- `connectivity_account_read_only_role_arn`

### Ingress NLB
- `ingress_nlb_dns_name`, `ingress_nlb_arn`, `ingress_nlb_security_group_id`
- `ingress_target_group_http_arn`, `ingress_target_group_https_arn`

### ALB
- `cloudfront_alb_arn`, `cloudfront_alb_dns_name`, `cloudfront_alb_security_group_id`
- `internal_alb_certificate_arn`, `internal_alb_certificate_validation_records`

### CloudFront VPC Origin
- `cloudfront_vpc_origin_id`, `cloudfront_vpc_origin_arn`

## References

- [AWS VPC Best Practices](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-security-best-practices.html)
- [VPC Endpoints](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints.html)
- [VPC Flow Logs](https://docs.aws.amazon.com/vpc/latest/userguide/flow-logs.html)
- [AWS Systems Manager Session Manager](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager.html)
- [AWS Well-Architected Framework - Security](https://docs.aws.amazon.com/wellarchitected/latest/security-pillar/welcome.html)
- [EBS Encryption by Default](https://docs.aws.amazon.com/ebs/latest/userguide/encryption-by-default.html)
- [IMDSv2 Best Practices](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-service.html)
- [CloudFront VPC Origins](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html)
- [AWS Load Balancer Controller - TargetGroupBinding](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/targetgroupbinding/targetgroupbinding/)
- [AWS RAM Resource Sharing](https://docs.aws.amazon.com/ram/latest/userguide/what-is.html)
