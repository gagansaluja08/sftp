# ---------- Custom IdP: AWS Transfer Family Toolkit (Argon2 module) ----------
# The IdP handler Lambda and its two DynamoDB tables are provisioned out-of-band
# by the toolkit-for-aws-transfer-family "custom-idp" SAM stack (see
# CUSTOM-IDP.md). Terraform locates those resources by stack name and manages
# the identity-provider and user records that drive authentication.

locals {
  idp_users_table     = "${var.idp_stack_name}_users"
  idp_providers_table = "${var.idp_stack_name}_identity_providers"
}

# The IdP handler Lambda created by the SAM stack. terraform apply must run
# *after* the SAM stack is deployed, or this lookup fails.
data "aws_lambda_function" "toolkit_idp" {
  function_name = "${var.idp_stack_name}-idp"
}

# Identity provider record: a "local password" provider backed by the argon2
# module. Argon2 verifies passwords against a hash stored in each user record,
# so the provider itself needs no configuration.
resource "aws_dynamodb_table_item" "local_password" {
  table_name = local.idp_providers_table
  hash_key   = "provider"

  item = jsonencode({
    provider = { S = "local_password" }
    module   = { S = "argon2" }
  })
}

# User record: maps the SFTP username to the local_password provider and
# carries the AWS Transfer session settings plus the Argon2 password hash.
# These settings previously lived in the Secrets Manager secret. The IdP
# handler lowercases the incoming username, so the key is stored lowercased.
resource "aws_dynamodb_table_item" "sftp_user" {
  table_name = local.idp_users_table
  hash_key   = "user"
  range_key  = "identity_provider_key"

  item = jsonencode({
    user                  = { S = lower(var.sftp_user_name) }
    identity_provider_key = { S = "local_password" }
    config = { M = {
      Role              = { S = aws_iam_role.sftp_user.arn }
      HomeDirectory     = { S = "/${aws_efs_file_system.sftp.id}${local.user_home_path}" }
      HomeDirectoryType = { S = "PATH" }
      PosixProfile = { M = {
        Uid = { S = tostring(var.posix_uid) }
        Gid = { S = tostring(var.posix_gid) }
      } }
      argon2_hash = { S = var.sftp_user_password_argon2_hash }
    } }
  })
}
