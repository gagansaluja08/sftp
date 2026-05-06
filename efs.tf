# ---------- Security groups ----------

resource "aws_security_group" "efs" {
  name_prefix = "${var.project_name}-efs-"
  description = "NFS access to EFS for SFTP and bootstrap"
  vpc_id      = data.aws_vpc.selected.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-efs-sg"
  }
}

resource "aws_security_group" "sftp_endpoint" {
  name_prefix = "${var.project_name}-sftp-"
  description = "SFTP traffic to Transfer Family VPC endpoint"
  vpc_id      = data.aws_vpc.selected.id

  ingress {
    description = "SFTP"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = local.allowed_client_cidrs
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-sftp-endpoint-sg"
  }
}

resource "aws_security_group" "lambda_efs" {
  name_prefix = "${var.project_name}-lambda-efs-"
  description = "Setup Lambda NFS egress to EFS"
  vpc_id      = data.aws_vpc.selected.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-lambda-efs-sg"
  }
}

resource "aws_security_group_rule" "efs_from_sftp" {
  type                     = "ingress"
  from_port                = 2049
  to_port                  = 2049
  protocol                 = "tcp"
  source_security_group_id = aws_security_group.sftp_endpoint.id
  security_group_id        = aws_security_group.efs.id
  description              = "NFS from SFTP endpoint"
}

resource "aws_security_group_rule" "efs_from_lambda" {
  type                     = "ingress"
  from_port                = 2049
  to_port                  = 2049
  protocol                 = "tcp"
  source_security_group_id = aws_security_group.lambda_efs.id
  security_group_id        = aws_security_group.efs.id
  description              = "NFS from setup Lambda"
}

# ---------- EFS file system ----------

resource "aws_efs_file_system" "sftp" {
  creation_token = "${var.project_name}-${random_id.suffix.hex}"
  encrypted      = true

  tags = {
    Name = "${var.project_name}-efs"
  }
}

resource "aws_efs_mount_target" "sftp" {
  for_each        = toset(local.subnet_ids)
  file_system_id  = aws_efs_file_system.sftp.id
  subnet_id       = each.value
  security_groups = [aws_security_group.efs.id]
}

# Access point used by the setup Lambda to bootstrap the user's home directory.
# CreationInfo creates the directory with the configured uid/gid/mode the first
# time the access point is mounted.
resource "aws_efs_access_point" "user_home" {
  file_system_id = aws_efs_file_system.sftp.id

  posix_user {
    uid = var.posix_uid
    gid = var.posix_gid
  }

  root_directory {
    path = local.user_home_path

    creation_info {
      owner_uid   = var.posix_uid
      owner_gid   = var.posix_gid
      permissions = "0755"
    }
  }

  tags = {
    Name = "${var.project_name}-${var.sftp_user_name}-ap"
  }
}

# ---------- IAM role assumed by Transfer Family for the SFTP user ----------

resource "aws_iam_role" "sftp_user" {
  name = "${var.project_name}-sftp-user-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "transfer.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "sftp_user_efs" {
  name = "${var.project_name}-sftp-efs-access"
  role = aws_iam_role.sftp_user.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "elasticfilesystem:ClientMount",
        "elasticfilesystem:ClientWrite",
        "elasticfilesystem:ClientRootAccess",
        "elasticfilesystem:DescribeMountTargets"
      ]
      Resource = aws_efs_file_system.sftp.arn
    }]
  })
}
