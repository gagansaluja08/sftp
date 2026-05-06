output "sftp_server_id" {
  description = "Transfer Family SFTP server ID"
  value       = aws_transfer_server.sftp.id
}

output "sftp_server_endpoint" {
  description = "SFTP endpoint hostname (resolves to private VPC ENIs only)"
  value       = aws_transfer_server.sftp.endpoint
}

output "sftp_user_name" {
  description = "SFTP username"
  value       = var.sftp_user_name
}

output "efs_file_system_id" {
  description = "EFS file system backing the SFTP server"
  value       = aws_efs_file_system.sftp.id
}

output "secret_arn" {
  description = "Secrets Manager secret holding the SFTP user's password"
  value       = aws_secretsmanager_secret.sftp_user.arn
}

output "fetch_password_command" {
  description = "Retrieve the auto-generated SFTP password"
  value       = "aws secretsmanager get-secret-value --secret-id ${aws_secretsmanager_secret.sftp_user.name} --region ${var.aws_region} --query SecretString --output text | jq -r .Password"
}

output "sftp_connect_command" {
  description = "Run from inside the VPC (or via VPN/peering) to connect"
  value       = "sftp ${var.sftp_user_name}@${aws_transfer_server.sftp.endpoint}"
}
