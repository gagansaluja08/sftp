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

output "idp_lambda_function" {
  description = "Custom IdP Lambda (from the toolkit SAM stack) wired to the SFTP server"
  value       = data.aws_lambda_function.toolkit_idp.function_name
}

output "idp_users_table" {
  description = "DynamoDB table holding the toolkit user records"
  value       = local.idp_users_table
}

output "sftp_connect_command" {
  description = "Run from inside the VPC (or via VPN/peering) to connect; authenticate with the password whose Argon2 hash you configured"
  value       = "sftp ${var.sftp_user_name}@${aws_transfer_server.sftp.endpoint}"
}
