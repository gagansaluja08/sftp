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

variable "idp_stack_name" {
  description = "Name of the toolkit-for-aws-transfer-family custom-idp SAM/CloudFormation stack. Terraform derives the IdP Lambda name (<stack>-idp) and DynamoDB table names (<stack>_users, <stack>_identity_providers) from it. The stack must be deployed before running terraform apply."
  type        = string
  default     = "sftp-sync-idp"
}

variable "sftp_user_password_argon2_hash" {
  description = "Argon2 PHC-format hash of the SFTP user's password. Generate with scripts/gen-argon2-hash.sh and place it in secrets.auto.tfvars. Stored in the toolkit's DynamoDB user record; the IdP Lambda verifies password logins against it."
  type        = string
  sensitive   = true
}
