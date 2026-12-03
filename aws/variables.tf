variable "aws_region" {
  description = "AWS region"
  type        = string
}

variable "package_url" {
  description = "URL to the granica package"
  type        = string
}

// This var is from project-n-setup
variable "manage_vpc" {
  type    = bool
  default = true
}

variable "deploy_emr" {
  type    = bool
  default = false
}

# When true, the admin/deployer role is scoped for the SERVERLESS (Fargate CP + EMR Serverless)
# deployment model: it drops the EKS/Karpenter permissions (EKS clusters, autoscaling groups, the
# Karpenter SQS/EventBridge interruption plumbing) and the classic-EMR + EFS policies, none of which
# the serverless path uses. The serverless-specific perms (ECS/ELB/EMR-Serverless/RDS/SecretsManager)
# are self-elevated by the krypton `serverless` module at deploy time, not granted here.
variable "serverless" {
  type    = bool
  default = false
}

variable "airflow_enabled" {
  type    = bool
  default = false
}

// Place admin-server in public subnet with a public IP
variable "public_ip_enabled" {
  type    = bool
  default = false
}

variable "ssh_ingress_cidrs" {
  type        = list(string)
  default     = ["0.0.0.0/0"]
  description = "CIDR blocks allowed to reach SSH on the admin server when public_ip_enabled is true. Set to [] to add no SSH rule (Session Manager and instance_connect do not need it)."
}

variable "server_name" {
  description = "Suffix for the admin server instance name"
  type        = string
  default     = "dev"
}

variable "vpc_cidr" {
  type        = string
  default     = "10.47.0.0/16"
  description = "The CIDR block for the VPC (only used when existing_vpc_id is not set)"
}

# --- Existing VPC: set existing_vpc_id (and subnets) to deploy into an existing VPC ---

variable "existing_vpc_id" {
  type        = string
  default     = ""
  description = "ID of an existing VPC. When set, deploy into this VPC and set existing_private_subnet_ids (and existing_public_subnet_ids if public_ip_enabled). When empty, a new VPC is created."
}

variable "existing_private_subnet_ids" {
  type        = list(string)
  default     = []
  description = "IDs of existing private subnets. Required when existing_vpc_id is set. Admin server is placed in the first subnet unless public_ip_enabled."
}

variable "existing_public_subnet_ids" {
  type        = list(string)
  default     = []
  description = "IDs of existing public subnets. Required when existing_vpc_id is set and public_ip_enabled is true."
}

# --- Optional: skip creating resources that may already exist ---

variable "create_s3_vpc_endpoint" {
  type        = bool
  default     = null
  description = "Set to false to skip creating the S3 Gateway VPC endpoint. When null, defaults to true unless the VPC's route tables already carry a route to the regional S3 prefix list (which would fail with RouteAlreadyExists)."
}

variable "create_ecr_vpc_endpoints" {
  type        = bool
  default     = false
  description = <<-EOT
    Create Interface VPC endpoints for ecr.api and ecr.dkr.

    Not needed to keep image pulls off NAT: ECR redirects layer downloads to S3,
    so the S3 Gateway endpoint carries effectively all pull bytes at no charge.
    These endpoints only cover the small control-plane calls (auth, manifest) and
    bill $0.01/hr per AZ per endpoint, so at normal pull volumes they cost more
    than the NAT processing they remove.

    Enable when the VPC must reach ECR without a NAT gateway at all.
  EOT
}

variable "instance_connect" {
  type        = string
  default     = ""
  description = <<-EOT
    Single knob for Instance Connect–style access (Session Manager remains available in all cases via the instance profile):
    - Leave empty (default): do not create an Instance Connect Endpoint; use Session Manager or your own path.
    - "create": create a new EC2 Instance Connect Endpoint and its security group.
    - A value starting with "sg-": do not create an endpoint; allow admin ingress from that security group (e.g. an existing Instance Connect endpoint or bastion).
  EOT

  validation {
    condition = (
      trimspace(var.instance_connect) == "" ||
      lower(trimspace(var.instance_connect)) == "create" ||
      startswith(lower(trimspace(var.instance_connect)), "sg-")
    )
    error_message = "instance_connect must be empty, \"create\", or a security group id starting with sg- (case-insensitive)."
  }
}

# IAM role / policy naming + permission boundary controls.
# These mirror the same-named variables in krypton (MR !1987) so the deployer's
# roles/policies follow the customer's naming convention, and the deployer is
# scoped to manage IAM in that same namespace (see locals in iam.tf).
variable "role_name_prefix" {
  type        = string
  default     = ""
  description = "Prefix prepended to every IAM role name created by this module (e.g. \"CustomerManaged-\")."
}

variable "role_path" {
  type        = string
  default     = "/"
  description = "IAM path for every IAM role created by this module (e.g. \"/OneCloud/\"). Must start and end with \"/\"."

  validation {
    condition     = can(regex("^/(.*/)?$", var.role_path))
    error_message = "role_path must start and end with \"/\" (e.g. \"/\" or \"/OneCloud/\")."
  }
}

variable "policy_name_prefix" {
  type        = string
  default     = ""
  description = "Prefix prepended to every IAM policy name created by this module (e.g. \"CustomerManaged_\"). Configured separately from role_name_prefix."
}

variable "policy_path" {
  type        = string
  default     = "/"
  description = "IAM path for every IAM policy created by this module (e.g. \"/\"). Must start and end with \"/\"."

  validation {
    condition     = can(regex("^/(.*/)?$", var.policy_path))
    error_message = "policy_path must start and end with \"/\" (e.g. \"/\")."
  }
}

variable "permission_boundary_arn" {
  type        = string
  default     = ""
  description = "ARN of an existing IAM policy to attach as the permissions boundary on IAM roles created by this module. Empty string means no boundary."
}

variable "permission_boundary_on_admin_role" {
  type        = bool
  default     = true
  description = <<-EOT
    Whether to attach permission_boundary_arn to the admin (deployer) role itself.
    On by default. Note: the admin role must create IAM roles/policies during
    deployment, so the configured boundary must permit the deployer's iam/ec2/eks
    write actions; set this false if the boundary would otherwise block them.
  EOT
}

# BYO admin role. When set, the admin (deployer) role and everything that defines
# it — instance profile, deploy/vpc/emr/efs policies, attachments — are not created.
# The customer pre-creates a role with equivalent permissions (e.g. under a
# restrictive permission boundary that blocks role creation), and the admin server
# EC2 instance uses custom_admin_instance_profile_name.
variable "custom_admin_role_arn" {
  type        = string
  default     = ""
  description = "If set, use this pre-existing IAM role for the admin (deployer) server instead of creating one. Skips the admin role, its instance profile, policies, and attachments. Requires custom_admin_instance_profile_name."
}

variable "custom_admin_instance_profile_name" {
  type        = string
  default     = ""
  description = "Name of a pre-existing instance profile (wrapping custom_admin_role_arn) attached to the admin server EC2 instance. Required when custom_admin_role_arn is set."
}

variable "interface_vpc_endpoints" {
  type        = list(string)
  default     = []
  description = <<-EOT
    AWS service short names to create Interface VPC endpoints for, e.g.
    ["sts", "kms", "logs", "secretsmanager"]. Rendered as
    com.amazonaws.<region>.<name> with private DNS enabled.

    Empty (default) creates nothing; traffic to these services continues to
    leave over NAT to public addresses.

    "sts" is effectively REQUIRED before enabling VPC CNI NetworkPolicy. A
    NetworkPolicy allowlist matches on destination IP, and the public STS
    address rotates (observed 44.248.101.11 -> 44.248.101.77 minutes apart), so
    no CIDR stays correct. Without the endpoint, IRSA credential refresh is
    denied and every pod loses its AWS credentials at expiry (~1h) -- after a
    deploy that reported success, because credentials are cached.

    Create these BEFORE the cluster's first `granica deploy`. Adding one to an
    existing deployment re-applies this stack, which does not know about the
    subnet tags krypton adds and will remove them (Tier, and
    kubernetes.io/cluster/<name>); -target does not protect you, because
    aws_vpc_endpoint.subnet_ids makes the subnets a dependency of the target.
    Snapshot the tags first and restore with `aws ec2 create-tags` if so.

    ECR has its own flag (create_ecr_vpc_endpoints) and is not repeated here.
  EOT

  validation {
    condition     = !contains(var.interface_vpc_endpoints, "s3")
    error_message = "S3 must use the Gateway endpoint (create_s3_vpc_endpoint), not an Interface endpoint."
  }

  validation {
    condition     = length(setintersection(toset(var.interface_vpc_endpoints), toset(["ecr.api", "ecr.dkr"]))) == 0
    error_message = "Use create_ecr_vpc_endpoints for ECR; listing it here would create a duplicate endpoint."
  }
}
