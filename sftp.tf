# ---------- AWS Transfer Family SFTP Server ----------
# Private VPC endpoint, EFS-backed. Authentication is delegated to the
# toolkit-for-aws-transfer-family custom-idp Lambda (Argon2 username/password).
# With AWS_LAMBDA identity there is no aws_transfer_user resource — the IdP
# Lambda's DynamoDB-backed response IS the user definition. The Lambda's
# transfer.amazonaws.com invoke permission is granted by the SAM stack.

resource "aws_transfer_server" "sftp" {
  identity_provider_type = "AWS_LAMBDA"
  function               = data.aws_lambda_function.toolkit_idp.arn
  endpoint_type          = "VPC"
  protocols              = ["SFTP"]
  domain                 = "EFS"

  endpoint_details {
    vpc_id             = data.aws_vpc.selected.id
    subnet_ids         = local.subnet_ids
    security_group_ids = [aws_security_group.sftp_endpoint.id]
  }

  tags = {
    Name = "${var.project_name}-sftp-server"
  }
}
