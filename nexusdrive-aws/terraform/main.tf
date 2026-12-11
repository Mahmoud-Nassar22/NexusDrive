# =============================================================================
# Creates ONLY: EFS (multi-AZ) + RDS (Multi-AZ) + security groups.
# The EKS cluster/VPC are created by eksctl BEFORE running this.
# =============================================================================

# ---------- Look up what eksctl created ----------
data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

data "aws_vpc" "this" {
  id = data.aws_eks_cluster.this.vpc_config[0].vpc_id
}

# eksctl tags private subnets with kubernetes.io/role/internal-elb=1
data "aws_subnets" "private" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.this.id]
  }
  tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
}

locals {
  cluster_sg_id = data.aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  db_port       = var.db_engine == "mysql" ? 3306 : 5432
  tags = {
    Project   = var.project
    ManagedBy = "terraform"
  }
}

# PrivateLink endpoints let the private worker nodes use Session Manager without
# public IPs or inbound access. The cluster security group is attached to the
# managed node group by EKS and is also used by the control plane.
resource "aws_security_group" "ssm_endpoints" {
  name_prefix = "${var.project}-ssm-endpoints-"
  description = "HTTPS from EKS cluster and worker nodes to Systems Manager endpoints"
  vpc_id      = data.aws_vpc.this.id

  ingress {
    description     = "SSM HTTPS from EKS cluster and worker nodes"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [local.cluster_sg_id]
  }

  # Security groups are stateful; response traffic is allowed automatically.
  egress = []

  tags = merge(local.tags, { Name = "${var.project}-ssm-endpoints-sg" })
}

resource "aws_vpc_endpoint" "ssm" {
  for_each = toset(["ssm", "ssmmessages"])

  vpc_id              = data.aws_vpc.this.id
  service_name        = "com.amazonaws.${var.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids          = data.aws_subnets.private.ids
  security_group_ids  = [aws_security_group.ssm_endpoints.id]

  tags = merge(local.tags, { Name = "${var.project}-${each.key}-vpce" })
}

# ---------- Security groups ----------
# Only worker nodes (cluster security group) can reach EFS and RDS.
resource "aws_security_group" "efs" {
  name_prefix = "${var.project}-efs-"
  description = "Allow NFS from EKS nodes"
  vpc_id      = data.aws_vpc.this.id

  ingress {
    description     = "NFS from EKS nodes"
    from_port       = 2049
    to_port         = 2049
    protocol        = "tcp"
    security_groups = [local.cluster_sg_id]
  }

  tags = merge(local.tags, { Name = "${var.project}-efs-sg" })
  lifecycle { create_before_destroy = true }
}

resource "aws_security_group" "rds" {
  name_prefix = "${var.project}-rds-"
  description = "Allow DB port from EKS nodes"
  vpc_id      = data.aws_vpc.this.id

  ingress {
    description     = "DB from EKS nodes"
    from_port       = local.db_port
    to_port         = local.db_port
    protocol        = "tcp"
    security_groups = [local.cluster_sg_id]
  }

  tags = merge(local.tags, { Name = "${var.project}-rds-sg" })
  lifecycle { create_before_destroy = true }
}

# ---------- EFS ----------
resource "aws_efs_file_system" "this" {
  creation_token   = "${var.project}-efs"
  encrypted        = true
  performance_mode = "generalPurpose"
  throughput_mode  = "elastic"

  lifecycle_policy {
    transition_to_ia = "AFTER_30_DAYS"
  }

  tags = merge(local.tags, { Name = "${var.project}-efs" })
}

# One mount target per private subnet (= one per AZ) => reachable from all nodes
resource "aws_efs_mount_target" "this" {
  for_each        = toset(data.aws_subnets.private.ids)
  file_system_id  = aws_efs_file_system.this.id
  subnet_id       = each.value
  security_groups = [aws_security_group.efs.id]
}

# Access point: forces uid/gid 1000 so non-root pods can write.
resource "aws_efs_access_point" "app" {
  file_system_id = aws_efs_file_system.this.id

  posix_user {
    uid = 1000
    gid = 1000
  }

  root_directory {
    path = "/app-data"
    creation_info {
      owner_uid   = 1000
      owner_gid   = 1000
      permissions = "0755"
    }
  }

  tags = merge(local.tags, { Name = "${var.project}-efs-ap" })

  depends_on = [aws_efs_mount_target.this]
}

# ---------- RDS (Multi-AZ, private) ----------
resource "aws_db_subnet_group" "this" {
  name       = "${var.project}-db-subnets"
  subnet_ids = data.aws_subnets.private.ids
  tags       = local.tags
}

resource "aws_db_instance" "this" {
  identifier = "${var.project}-db"

  engine         = var.db_engine
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = var.db_name
  username = var.db_username
  # AWS generates the password and stores it in Secrets Manager (not in code!)
  manage_master_user_password = true

  multi_az               = true # standby replica in the 2nd AZ, automatic failover
  publicly_accessible    = false
  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.rds.id]

  backup_retention_period    = 7
  auto_minor_version_upgrade = true
  deletion_protection        = var.deletion_protection
  skip_final_snapshot        = var.skip_final_snapshot
  final_snapshot_identifier  = var.skip_final_snapshot ? null : "${var.project}-db-final"

  tags = local.tags
}
