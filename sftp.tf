# ---------- AWS Transfer Family SFTP Server ----------
# Private VPC endpoint, EFS-backed, custom Lambda identity provider for
# username/password auth. With AWS_LAMBDA identity, there is no
# aws_transfer_user resource — the Lambda response IS the user definition.

resource "aws_transfer_server" "sftp" {
  identity_provider_type = "AWS_LAMBDA"
  function               = aws_lambda_function.auth.arn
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
