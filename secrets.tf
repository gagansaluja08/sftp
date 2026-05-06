resource "random_password" "sftp_user" {
  length           = 24
  special          = true
  override_special = "!@#%^*()-_=+[]{}"
}

resource "aws_secretsmanager_secret" "sftp_user" {
  name        = "${var.project_name}/sftp/${var.sftp_user_name}"
  description = "SFTP credentials and POSIX profile for ${var.sftp_user_name}"

  tags = {
    Name = "${var.project_name}-sftp-${var.sftp_user_name}"
  }
}

resource "aws_secretsmanager_secret_version" "sftp_user" {
  secret_id = aws_secretsmanager_secret.sftp_user.id
  secret_string = jsonencode({
    Password      = random_password.sftp_user.result
    Role          = aws_iam_role.sftp_user.arn
    HomeDirectory = "/${aws_efs_file_system.sftp.id}${local.user_home_path}"
    PosixProfile = {
      Uid = var.posix_uid
      Gid = var.posix_gid
    }
  })
}
