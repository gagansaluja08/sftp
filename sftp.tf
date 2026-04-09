# ---------- AWS Transfer Family SFTP Server ----------

resource "aws_transfer_server" "sftp" {
  identity_provider_type = "SERVICE_MANAGED"
  endpoint_type          = "PUBLIC"
  protocols              = ["SFTP"]

  tags = {
    Name = "${var.project_name}-sftp-server"
  }
}

# IAM role for SFTP user to access S3
resource "aws_iam_role" "sftp_user" {
  name = "${var.project_name}-sftp-user-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "transfer.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "sftp_user_s3" {
  name = "${var.project_name}-sftp-s3-access"
  role = aws_iam_role.sftp_user.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:ListBucket"
        ]
        Resource = aws_s3_bucket.sftp.arn
      },
      {
        Effect = "Allow"
        Action = [
          "s3:PutObject",
          "s3:GetObject",
          "s3:DeleteObject",
          "s3:GetObjectVersion"
        ]
        Resource = "${aws_s3_bucket.sftp.arn}/*"
      }
    ]
  })
}

# SFTP user
resource "aws_transfer_user" "sftp_user" {
  server_id = aws_transfer_server.sftp.id
  user_name = var.sftp_user_name
  role      = aws_iam_role.sftp_user.arn

  home_directory_type = "LOGICAL"

  home_directory_mappings {
    entry  = "/inbound"
    target = "/${aws_s3_bucket.sftp.id}/inbound"
  }

  home_directory_mappings {
    entry  = "/outbound"
    target = "/${aws_s3_bucket.sftp.id}/outbound"
  }

  tags = {
    Name = "${var.project_name}-sftp-user"
  }
}

resource "aws_transfer_ssh_key" "sftp_user" {
  server_id = aws_transfer_server.sftp.id
  user_name = aws_transfer_user.sftp_user.user_name
  body      = tls_private_key.sftp.public_key_openssh
}
