variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Project name used for resource naming"
  type        = string
  default     = "sftp-sync"
}

variable "sftp_user_name" {
  description = "SFTP username"
  type        = string
  default     = "sftpuser"
}

variable "ec2_instance_type" {
  description = "EC2 instance type"
  type        = string
  default     = "t3.micro"
}

variable "sync_interval_minutes" {
  description = "How often (in minutes) to sync between S3 and EC2"
  type        = number
  default     = 5
}

variable "sync_local_path" {
  description = "Local path on EC2 for synced files"
  type        = string
  default     = "/opt/sftp-sync"
}

variable "allowed_ssh_cidr" {
  description = "CIDR block allowed to SSH into EC2"
  type        = string
  default     = "0.0.0.0/0"
}
