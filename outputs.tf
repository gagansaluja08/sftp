output "s3_bucket_name" {
  description = "S3 bucket name"
  value       = aws_s3_bucket.sftp.id
}

output "sftp_server_endpoint" {
  description = "SFTP server endpoint"
  value       = aws_transfer_server.sftp.endpoint
}

output "sftp_server_id" {
  description = "SFTP server ID"
  value       = aws_transfer_server.sftp.id
}

output "sftp_connection_string" {
  description = "Command to connect via SFTP"
  value       = "sftp -i sftp-key.pem ${var.sftp_user_name}@${aws_transfer_server.sftp.endpoint}"
}

output "ec2_public_ip" {
  description = "EC2 instance public IP"
  value       = aws_instance.sync.public_ip
}

output "ec2_ssh_command" {
  description = "Command to SSH into EC2"
  value       = "ssh -i ec2-key.pem ec2-user@${aws_instance.sync.public_ip}"
}

output "sync_local_path" {
  description = "Path on EC2 where files are synced"
  value       = var.sync_local_path
}
