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

variable "vpc_id" {
  description = "VPC to deploy into. Leave empty to use the default VPC."
  type        = string
  default     = ""
}

variable "subnet_ids" {
  description = "Subnet IDs (recommend >=2 different AZs) for the SFTP VPC endpoint. If empty, all subnets in the chosen VPC are used."
  type        = list(string)
  default     = []
}

variable "allowed_client_cidrs" {
  description = "CIDR blocks allowed to reach the SFTP endpoint on port 22. If empty, defaults to the chosen VPC's CIDR."
  type        = list(string)
  default     = []
}

variable "idp_stack_name" {
  description = "Name of the toolkit-for-aws-transfer-family custom-idp SAM/CloudFormation stack. Terraform derives the IdP Lambda name (<stack>-idp) and DynamoDB table names (<stack>_users, <stack>_identity_providers) from it. The stack must be deployed before running terraform apply."
  type        = string
  default     = "sftp-sync-idp"
}

variable "sftp_users" {
  description = "Map of SFTP username => Argon2 password hash. Generate hashes with scripts/gen-argon2-users.sh (bulk) or scripts/gen-argon2-hash.sh (single) and set this map in secrets.auto.tfvars. Each user gets a dedicated S3 folder home/<username>/ and is isolated to it."
  type        = map(string)
  default     = {}
  sensitive   = true
}
