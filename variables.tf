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

variable "vpc_id" {
  description = "VPC to deploy into. Leave empty to use the default VPC."
  type        = string
  default     = ""
}

variable "subnet_ids" {
  description = "Subnet IDs (recommend >=2 different AZs) for the SFTP VPC endpoint and EFS mount targets. If empty, all subnets in the chosen VPC are used."
  type        = list(string)
  default     = []
}

variable "allowed_client_cidrs" {
  description = "CIDR blocks allowed to reach the SFTP endpoint on port 22. If empty, defaults to the chosen VPC's CIDR."
  type        = list(string)
  default     = []
}

variable "posix_uid" {
  description = "POSIX UID for the SFTP user on EFS"
  type        = number
  default     = 1000
}

variable "posix_gid" {
  description = "POSIX GID for the SFTP user on EFS"
  type        = number
  default     = 1000
}
