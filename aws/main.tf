# Add this data source to get all AZs in the region
data "aws_availability_zones" "available" {
  state = "available"
}

# Optional: existing VPC and route tables when existing_vpc_id is set
data "aws_vpc" "existing" {
  count = length(var.existing_vpc_id) > 0 ? 1 : 0
  id    = var.existing_vpc_id
}

data "aws_route_tables" "existing" {
  count  = length(var.existing_vpc_id) > 0 ? 1 : 0
  vpc_id = var.existing_vpc_id
}

# Routes of each existing route table, to detect an S3 gateway endpoint already
# attached to the VPC. Empty for a VPC we create, which never has one yet.
data "aws_route_table" "existing" {
  for_each       = length(var.existing_vpc_id) > 0 ? toset(data.aws_route_tables.existing[0].ids) : toset([])
  route_table_id = each.value
}

data "aws_ec2_managed_prefix_list" "s3" {
  name = "com.amazonaws.${var.aws_region}.s3"
}

locals {
  # IAM naming + boundary lines for krypton's config.tfvars, included only for vars
  # that differ from their defaults, so we never write blanks/defaults that would
  # override krypton's own defaults. Empty string when everything is at defaults.
  iam_config_tfvars = join("", concat(
    var.role_path != "/" ? ["role_path               = \"${var.role_path}\"\n"] : [],
    var.role_name_prefix != "" ? ["role_name_prefix        = \"${var.role_name_prefix}\"\n"] : [],
    var.policy_name_prefix != "" ? ["policy_name_prefix      = \"${var.policy_name_prefix}\"\n"] : [],
    var.policy_path != "/" ? ["policy_path             = \"${var.policy_path}\"\n"] : [],
    var.permission_boundary_arn != "" ? ["permission_boundary_arn = \"${var.permission_boundary_arn}\"\n"] : [],
  ))
}

module "vpc" {
  count   = length(var.existing_vpc_id) > 0 ? 0 : 1
  source  = "terraform-aws-modules/vpc/aws"
  version = "5.7.1"

  name = "granica-vpc-${var.server_name}"
  cidr = var.vpc_cidr
  azs  = data.aws_availability_zones.available.names

  # Derive private subnets
  # cidrsubnet(base_cidr, new_bits, net_num)
  # /16 with 4 new bits creates /20 subnets. net_num indexes which /20 segment is chosen.
  private_subnets = [
    for i in range(length(data.aws_availability_zones.available.names)) :
    cidrsubnet(var.vpc_cidr, 4, i)
  ]

  # Derive public subnets (starting after the private ones to avoid overlap)
  public_subnets = [
    for i in range(length(data.aws_availability_zones.available.names)) :
    cidrsubnet(var.vpc_cidr, 4, i + length(data.aws_availability_zones.available.names))
  ]

  enable_nat_gateway      = true
  single_nat_gateway      = true
  one_nat_gateway_per_az  = false
  map_public_ip_on_launch = false

  # Required for private_dns_enabled on the ECR interface endpoints.
  enable_dns_hostnames = true
  enable_dns_support   = true

  public_subnet_tags = {
    "Name" = "granica-vpc-${var.server_name}-public-subnet"
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
    "Name"                            = "granica-vpc-${var.server_name}-private-subnet"
  }
}

check "existing_vpc_subnets" {
  assert {
    condition     = length(var.existing_vpc_id) == 0 || length(var.existing_private_subnet_ids) > 0
    error_message = "When existing_vpc_id is set, existing_private_subnet_ids must have at least one subnet."
  }
  assert {
    condition     = length(var.existing_vpc_id) == 0 || !var.public_ip_enabled || length(var.existing_public_subnet_ids) > 0
    error_message = "When existing_vpc_id is set and public_ip_enabled is true, existing_public_subnet_ids must have at least one subnet."
  }
  assert {
    condition = (
      length(var.existing_vpc_id) == 0 ||
      !(var.create_ecr_vpc_endpoints || length(var.interface_vpc_endpoints) > 0) ||
      (data.aws_vpc.existing[0].enable_dns_hostnames && data.aws_vpc.existing[0].enable_dns_support)
    )
    error_message = "Interface endpoints require enableDnsHostnames and enableDnsSupport on the VPC; without both, private DNS does not take effect, image pulls stay on the NAT gateway and interface_vpc_endpoints services stay on their public endpoints."
  }
}

locals {
  use_existing_vpc         = length(var.existing_vpc_id) > 0
  instance_connect_trimmed = trimspace(var.instance_connect)
  create_eic_resources     = lower(local.instance_connect_trimmed) == "create"
  use_existing_eice_sg     = local.instance_connect_trimmed != "" && startswith(lower(local.instance_connect_trimmed), "sg-")
  instance_connect_sg_id   = local.use_existing_eice_sg ? lower(local.instance_connect_trimmed) : null
  vpc_id                   = local.use_existing_vpc ? var.existing_vpc_id : module.vpc[0].vpc_id
  vpc_cidr_block           = local.use_existing_vpc ? data.aws_vpc.existing[0].cidr_block : module.vpc[0].vpc_cidr_block
  vpc_cidr_blocks          = local.use_existing_vpc ? [for a in data.aws_vpc.existing[0].cidr_block_associations : a.cidr_block] : [module.vpc[0].vpc_cidr_block]
  private_subnet_ids       = local.use_existing_vpc ? var.existing_private_subnet_ids : module.vpc[0].private_subnets
  public_subnet_ids        = local.use_existing_vpc ? var.existing_public_subnet_ids : module.vpc[0].public_subnets
  route_table_ids          = local.use_existing_vpc ? data.aws_route_tables.existing[0].ids : concat(module.vpc[0].public_route_table_ids, module.vpc[0].private_route_table_ids)
  target_subnet_id         = var.public_ip_enabled ? local.public_subnet_ids[0] : local.private_subnet_ids[0]

  # A gateway endpoint installs a prefix-list route into every route table it is
  # attached to, so creating a second one fails with RouteAlreadyExists. Detect
  # the route rather than assuming a BYO VPC already has one -- most do not, and
  # skipping it sends every ECR layer download through the NAT gateway.
  s3_endpoint_route_exists = anytrue([
    for rt in data.aws_route_table.existing :
    anytrue([for r in rt.routes : r.destination_prefix_list_id == data.aws_ec2_managed_prefix_list.s3.id])
  ])
  create_s3_vpc_endpoint = coalesce(var.create_s3_vpc_endpoint, !local.s3_endpoint_route_exists)
}

resource "aws_security_group" "ec2_instance_connect" {
  count  = local.create_eic_resources ? 1 : 0
  vpc_id = local.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [local.vpc_cidr_block]
  }
}

resource "aws_ec2_instance_connect_endpoint" "main" {
  count = local.create_eic_resources ? 1 : 0
  # https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/connect-using-eice.html#ec2-instance-connect-endpoint-limitations
  preserve_client_ip = false
  subnet_id          = local.target_subnet_id
  security_group_ids = [aws_security_group.ec2_instance_connect[0].id]
}

# S3 Gateway VPC endpoint; skip when VPC already has one (avoids RouteAlreadyExists) or create_s3_vpc_endpoint = false
resource "aws_vpc_endpoint" "s3" {
  count = local.create_s3_vpc_endpoint ? 1 : 0

  vpc_id            = local.vpc_id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"

  route_table_ids = local.route_table_ids
  tags = {
    Name = "granica-vpc-s3-endpoint"
  }
}

# ECR Interface endpoints. Off by default -- see create_ecr_vpc_endpoints.
resource "aws_security_group" "vpc_endpoints" {
  count  = var.create_ecr_vpc_endpoints || length(var.interface_vpc_endpoints) > 0 ? 1 : 0
  vpc_id = local.vpc_id

  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = local.vpc_cidr_blocks
  }

  tags = {
    Name = "granica-vpc-endpoints"
  }
}

resource "aws_vpc_endpoint" "ecr" {
  for_each = var.create_ecr_vpc_endpoints ? toset(["ecr.api", "ecr.dkr"]) : toset([])

  vpc_id            = local.vpc_id
  service_name      = "com.amazonaws.${var.aws_region}.${each.key}"
  vpc_endpoint_type = "Interface"

  subnet_ids         = local.private_subnet_ids
  security_group_ids = [aws_security_group.vpc_endpoints[0].id]

  # Without this the stock ECR hostnames keep resolving to public IPs and pulls
  # silently stay on NAT. Requires DNS hostnames and support on the VPC.
  private_dns_enabled = true

  tags = {
    Name = "granica-vpc-${each.key}-endpoint"
  }
}

# Generic AWS-service interface endpoints. Separate from the ECR pair above
# because the driver is different: ECR is a NAT-cost optimisation, these are a
# correctness requirement once VPC CNI NetworkPolicy is on. A NetworkPolicy
# allowlist is IP-based, and the public addresses for STS (and the CP's ALB)
# rotate, so there is no CIDR that stays correct -- an endpoint is what turns a
# rotating public address into a stable in-VPC /32.
resource "aws_vpc_endpoint" "interface" {
  for_each = toset(var.interface_vpc_endpoints)

  vpc_id            = local.vpc_id
  service_name      = "com.amazonaws.${var.aws_region}.${each.key}"
  vpc_endpoint_type = "Interface"

  subnet_ids         = local.private_subnet_ids
  security_group_ids = [aws_security_group.vpc_endpoints[0].id]

  # Without this the stock hostname keeps resolving to a public IP and the
  # endpoint is inert. Requires DNS hostnames and support on the VPC.
  private_dns_enabled = true

  tags = {
    Name = "granica-vpc-${each.key}-endpoint"
  }
}

resource "aws_security_group" "admin_server" {
  vpc_id = local.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  dynamic "ingress" {
    for_each = local.create_eic_resources ? [1] : []
    content {
      from_port       = 0
      to_port         = 0
      protocol        = "-1"
      security_groups = [aws_security_group.ec2_instance_connect[0].id]
    }
  }

  dynamic "ingress" {
    for_each = local.use_existing_eice_sg ? [1] : []
    content {
      from_port       = 0
      to_port         = 0
      protocol        = "-1"
      security_groups = [local.instance_connect_sg_id]
    }
  }

  ingress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [local.vpc_cidr_block]
  }


  dynamic "ingress" {
    for_each = var.public_ip_enabled ? [1] : []
    content {
      from_port   = 22
      to_port     = 22
      protocol    = "tcp"
      cidr_blocks = ["0.0.0.0/0"]
    }
  }
}

# TODO: Specify the exact AMI to use for now, as the latest AMI (al2023-ami-2023.6.20241121.0-kernel-6.1-x86_64) is not working for python ensurepip
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"] # Required by AWS provider v6+

  filter {
    name   = "name"
    values = ["al2023-ami-2023*"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
}

resource "aws_instance" "admin_server" {
  depends_on = [
    aws_ec2_instance_connect_endpoint.main,
    aws_vpc_endpoint.s3
  ]
  ami           = data.aws_ami.al2023.id
  instance_type = "t2.small"
  subnet_id     = local.target_subnet_id

  iam_instance_profile = local.byo_admin_role ? var.custom_admin_instance_profile_name : aws_iam_instance_profile.admin[0].name

  vpc_security_group_ids = [aws_security_group.admin_server.id]

  associate_public_ip_address = var.public_ip_enabled

  user_data = <<EOF
#!/bin/bash

echo "Enter Granica user-data script"

# Wait for outbound HTTPS egress before continuing. ICMP/ping may be blocked by
# the environment; only HTTPS egress is required. Bounded so it cannot spin forever.
echo "Checking for outbound HTTPS connectivity..."
connectivity_url="https://s3.amazonaws.com"
max_wait=300
waited=0
until curl --silent --show-error --max-time 10 --output /dev/null "$connectivity_url"; do
    if [ $waited -ge $max_wait ]; then
        echo "WARNING: No HTTPS egress to $connectivity_url after $max_wait seconds; proceeding anyway."
        break
    fi
    echo "Waiting for HTTPS egress to become available... ($waited/$max_wait seconds)"
    sleep 5
    waited=$((waited + 5))
done

# Wait for any in-progress yum operation to finish. Bounded so a hung yum or a
# stale /var/run/yum.pid cannot make this spin forever; after the cap we warn and
# proceed (the install retry loop below will surface a clear error if yum is wedged).
yum_max_wait=600
yum_waited=0
while [ -f /var/run/yum.pid ] || pgrep -x yum > /dev/null; do
  if [ $yum_waited -ge $yum_max_wait ]; then
    echo "WARNING: yum still busy after $yum_max_wait seconds; proceeding anyway."
    break
  fi
  echo "Waiting for other yum operations to complete... ($yum_waited/$yum_max_wait seconds)"
  sleep 5  # waits 5 seconds before checking again
  yum_waited=$((yum_waited + 5))
done

# Install pip for root and ec2-user
cd /tmp && curl -O https://bootstrap.pypa.io/get-pip.py && chmod +x get-pip.py && python3 /tmp/get-pip.py
su ec2-user -c 'python3 /tmp/get-pip.py'

max_attempts=5
attempt_num=1
success=false
while [ $success = false ] && [ $attempt_num -le $max_attempts ]; do
  echo "Trying yum install of dependencies"
  yum update -y
  yum -y install jq git libxcrypt-compat cronie cronie-anacron wget openssl-devel readline-devel ncurses-c++-libs ncurses-devel sqlite sqlite-devel tk tk-devel gcc glib2-devel glibc-devel glibc-headers
  # Check the exit code of the command
  if [ $? -eq 0 ]; then
    echo "Yum update and install of dependencies succeeded"
    success=true
  else
    echo "Attempt $attempt_num failed. Sleeping for 5 seconds and trying again..."
    sleep 5
    ((attempt_num++))
  fi
done

if [ "$success" = false ]; then
  echo "ERROR: Failed to install dependencies after $max_attempts attempts"
fi

# Enable and start cron service
echo "Enabling and starting cron service..."
systemctl enable crond
systemctl start crond
if systemctl is-active --quiet crond; then
  echo "Cron service started successfully"
else
  echo "ERROR: Failed to start cron service"
fi

echo "Place resource ids at /home/ec2-user/config.tfvars"
echo "vpc_id             = \"${local.vpc_id}\"" > /home/ec2-user/config.tfvars
echo 'private_subnet_ids = ${jsonencode(local.private_subnet_ids)}' >> /home/ec2-user/config.tfvars
echo 'public_subnet_ids  = ${jsonencode(local.public_subnet_ids)}' >> /home/ec2-user/config.tfvars
echo 'subnet_az_ids      = ${jsonencode(data.aws_availability_zones.available.zone_ids)}' >> /home/ec2-user/config.tfvars
echo 'multi_az           = true' >> /home/ec2-user/config.tfvars
echo "admin_server_name  = \"granica-admin-server-${var.server_name}\"" >> /home/ec2-user/config.tfvars
echo "owner_id           = \"${data.aws_caller_identity.current.user_id}\"" >> /home/ec2-user/config.tfvars
echo "owner_arn          = \"${data.aws_caller_identity.current.arn}\"" >> /home/ec2-user/config.tfvars
# IAM naming + permission boundary for krypton's aws infra (only vars set to
# non-defaults; names must match krypton's variables). Writes nothing at defaults.
printf '%s' '${local.iam_config_tfvars}' >> /home/ec2-user/config.tfvars
chown ec2-user:ec2-user /home/ec2-user/config.tfvars

if [ -n "${var.package_url}" ]; then
max_attempts=5
attempt_num=1
success=false
while [ $success = false ] && [ $attempt_num -le $max_attempts ]; do
  echo "Trying download of Granica rpm"
  wget --directory-prefix=/home/ec2-user ${var.package_url}
  yum -y install ${var.package_url}
  # Check the exit code of the command
  if [ $? -eq 0 ]; then
    echo "Yum install succeeded"
    success=true
  else
    echo "Attempt $attempt_num failed. Sleeping for 5 seconds and trying again..."
    sleep 5
    ((attempt_num++))
  fi
done

if [ "$success" = false ]; then
  echo "ERROR: Failed to install Granica package after $max_attempts attempts"
fi
else
  echo "Skipping Granica RPM installation; deployer tools will be installed separately."
fi

# Verify cron is still running after RPM installation
echo "Verifying cron service status after RPM installation..."
if systemctl is-active --quiet crond; then
  echo "VERIFICATION: Cron service is running properly"
else
  echo "ERROR: Cron service is not running, attempting to restart..."
  systemctl restart crond
  if systemctl is-active --quiet crond; then
    echo "RECOVERY: Cron service restarted successfully"
  else
    echo "CRITICAL ERROR: Failed to restart cron service"
  fi
fi

echo 'export PATH=~/.local/bin:$PATH' >> /home/ec2-user/.bash_profile && chown ec2-user /home/ec2-user/.bash_profile
su ec2-user -c 'source ~/.bash_profile && aws configure set region ${var.aws_region}'

mkdir -p /home/ec2-user/.project-n/aws/default/infrastructure
echo '{"default_platform":"aws"}' > /home/ec2-user/.project-n/config
chmod -R 755 /home/ec2-user/.project-n
chown -R ec2-user /home/ec2-user/.project-n
echo "Finish Granica user-data script"
EOF

  tags = {
    Name = "granica-admin-server-${var.server_name}"
    imds = "secure"
  }
}

output "admin_server_ec2_instance_connect_endpoint_connect_command" {
  description = "CLI hint: EC2 Instance Connect when an endpoint is used; otherwise Session Manager (see README: ssm-user vs ec2-user)."
  value = local.create_eic_resources ? (
    "aws ec2-instance-connect ssh --instance-id ${aws_instance.admin_server.id} --connection-type eice --region ${var.aws_region}"
    ) : local.use_existing_eice_sg ? (
    "Instance Connect via security group ${local.instance_connect_sg_id} (use your org's EIC/SSH path)."
    ) : join("\n", [
      "aws ssm start-session --target ${aws_instance.admin_server.id} --region ${var.aws_region}",
      "",
      "Session Manager starts a shell as ssm-user. Switch to ec2-user for Granica files and typical workflows: sudo su - ec2-user",
  ])
}
