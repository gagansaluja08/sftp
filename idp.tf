# ---------- Custom IdP: AWS Transfer Family Toolkit (Argon2 module) ----------
# The IdP handler Lambda and its two DynamoDB tables are provisioned out-of-band
# by the toolkit-for-aws-transfer-family "custom-idp" SAM stack (see
# CUSTOM-IDP.md). Terraform locates those resources by stack name and manages
# the identity-provider record and one record per SFTP user.

locals {
  idp_users_table     = "${var.idp_stack_name}_users"
  idp_providers_table = "${var.idp_stack_name}_identity_providers"

  # Per-session scope-down policy. AWS Transfer substitutes ${transfer:UserName}
  # at login time; the doubled $$ escapes it from Terraform interpolation. This
  # confines every session to that user's own home/<username>/ prefix even
  # though all users share a single IAM role.
  session_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListOwnFolder"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.sftp.arn
        Condition = {
          StringLike = {
            "s3:prefix" = [
              "home/$${transfer:UserName}",
              "home/$${transfer:UserName}/*",
            ]
          }
        }
      },
      {
        Sid    = "AccessOwnObjects"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:DeleteObject",
          "s3:GetObjectVersion",
          "s3:GetObjectAttributes",
        ]
        Resource = "${aws_s3_bucket.sftp.arn}/home/$${transfer:UserName}/*"
      },
    ]
  })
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

# One record per SFTP user. Each record carries the user's Argon2 password
# hash, a dedicated S3 home directory (home/<username>/), and the scope-down
# policy that isolates the session to that directory. The IdP handler
# lowercases the incoming username, so keys are stored lowercased.
resource "aws_dynamodb_table_item" "sftp_user" {
  # for_each keys must be non-sensitive (they become resource instance keys),
  # so iterate over the usernames; the hash is looked up from the sensitive map.
  for_each = nonsensitive(toset(keys(var.sftp_users)))

  table_name = local.idp_users_table
  hash_key   = "user"
  range_key  = "identity_provider_key"

  item = jsonencode({
    user                  = { S = lower(each.key) }
    identity_provider_key = { S = "local_password" }
    config = { M = {
      Role              = { S = aws_iam_role.sftp_user.arn }
      HomeDirectory     = { S = "/${aws_s3_bucket.sftp.id}/home/${lower(each.key)}" }
      HomeDirectoryType = { S = "PATH" }
      Policy            = { S = local.session_policy }
      argon2_hash       = { S = var.sftp_users[each.key] }
    } }
  })
}

# Preserve the original single-user record's identity when refactoring to
# for_each — Terraform updates it in place instead of destroy/recreate.
moved {
  from = aws_dynamodb_table_item.sftp_user
  to   = aws_dynamodb_table_item.sftp_user["sftpuser"]
}
