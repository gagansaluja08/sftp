# ---------- AWS Transfer Family SFTP Server ----------
# VPC-private endpoint, S3-backed. Authentication is delegated to the
# toolkit-for-aws-transfer-family custom-idp Lambda (Argon2 username/password).
# With AWS_LAMBDA identity there is no aws_transfer_user resource — the IdP
# Lambda's DynamoDB-backed response IS the user definition. The Lambda's
# transfer.amazonaws.com invoke permission is granted by the SAM stack.

resource "aws_transfer_server" "sftp" {
  identity_provider_type = "AWS_LAMBDA"
  function               = data.aws_lambda_function.toolkit_idp.arn
  endpoint_type          = "VPC"
  protocols              = ["SFTP"]
  domain                 = "S3"

  # S3 is not a POSIX filesystem: SFTP clients issue SETSTAT/FSETSTAT to set
  # timestamps and permissions after an upload, which S3 cannot honor.
  # ENABLE_NO_OP makes Transfer acknowledge those calls as no-ops instead of
  # returning an error to the client.
  protocol_details {
    set_stat_option = "ENABLE_NO_OP"
  }

  endpoint_details {
    vpc_id             = data.aws_vpc.selected.id
    subnet_ids         = local.subnet_ids
    security_group_ids = [aws_security_group.sftp_endpoint.id]
  }

  tags = {
    Name = "${var.project_name}-sftp-server"
  }
}

# ---------- Security group for the SFTP VPC endpoint ----------

resource "aws_security_group" "sftp_endpoint" {
  name_prefix = "${var.project_name}-sftp-"
  description = "SFTP traffic to Transfer Family VPC endpoint"
  vpc_id      = data.aws_vpc.selected.id

  ingress {
    description = "SFTP"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = local.allowed_client_cidrs
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.project_name}-sftp-endpoint-sg"
  }
}
