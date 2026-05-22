output "sftp_server_id" {
  description = "Transfer Family SFTP server ID"
  value       = aws_transfer_server.sftp.id
}

output "sftp_server_endpoint" {
  description = "SFTP endpoint hostname (resolves to private VPC ENIs only)"
  value       = aws_transfer_server.sftp.endpoint
}

output "sftp_usernames" {
  description = "SFTP usernames currently provisioned"
  value       = nonsensitive(keys(var.sftp_users))
}

output "sftp_user_count" {
  description = "Number of SFTP users provisioned"
  value       = nonsensitive(length(var.sftp_users))
}

output "s3_bucket" {
  description = "S3 bucket backing the SFTP server; each user is isolated to home/<username>/"
  value       = aws_s3_bucket.sftp.id
}

output "idp_lambda_function" {
  description = "Custom IdP Lambda (from the toolkit SAM stack) wired to the SFTP server"
  value       = data.aws_lambda_function.toolkit_idp.function_name
}

output "idp_users_table" {
  description = "DynamoDB table holding the toolkit user records"
  value       = local.idp_users_table
}

output "sftp_connect_hint" {
  description = "How to connect (run from inside the VPC or via the bastion)"
  value       = "sftp <username>@${aws_transfer_server.sftp.endpoint}"
}
