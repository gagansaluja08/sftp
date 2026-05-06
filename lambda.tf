# ---------- Auth Lambda (custom identity provider) ----------

data "archive_file" "auth" {
  type        = "zip"
  source_file = "${path.module}/lambda/auth.py"
  output_path = "${path.module}/lambda/auth.zip"
}

resource "aws_iam_role" "lambda_auth" {
  name = "${var.project_name}-lambda-auth-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_auth_basic" {
  role       = aws_iam_role.lambda_auth.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "lambda_auth_secrets" {
  name = "${var.project_name}-lambda-auth-secrets"
  role = aws_iam_role.lambda_auth.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue"]
      Resource = "${aws_secretsmanager_secret.sftp_user.arn}*"
    }]
  })
}

resource "aws_lambda_function" "auth" {
  function_name    = "${var.project_name}-sftp-auth"
  role             = aws_iam_role.lambda_auth.arn
  filename         = data.archive_file.auth.output_path
  source_code_hash = data.archive_file.auth.output_base64sha256
  handler          = "auth.lambda_handler"
  runtime          = "python3.12"
  timeout          = 10

  environment {
    variables = {
      SECRET_PREFIX = "${var.project_name}/sftp"
    }
  }

  tags = {
    Name = "${var.project_name}-sftp-auth"
  }
}

resource "aws_lambda_permission" "transfer_invoke" {
  statement_id  = "AllowTransferInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.auth.function_name
  principal     = "transfer.amazonaws.com"
  source_arn    = aws_transfer_server.sftp.arn
}

# ---------- Setup Lambda (one-shot EFS home directory bootstrap) ----------

data "archive_file" "setup" {
  type        = "zip"
  source_file = "${path.module}/lambda/setup.py"
  output_path = "${path.module}/lambda/setup.zip"
}

resource "aws_iam_role" "lambda_setup" {
  name = "${var.project_name}-lambda-setup-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_setup_basic" {
  role       = aws_iam_role.lambda_setup.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy_attachment" "lambda_setup_vpc" {
  role       = aws_iam_role.lambda_setup.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy" "lambda_setup_efs" {
  name = "${var.project_name}-lambda-setup-efs"
  role = aws_iam_role.lambda_setup.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "elasticfilesystem:ClientMount",
        "elasticfilesystem:ClientWrite",
        "elasticfilesystem:ClientRootAccess"
      ]
      Resource = aws_efs_file_system.sftp.arn
    }]
  })
}

resource "aws_lambda_function" "setup" {
  function_name    = "${var.project_name}-sftp-setup"
  role             = aws_iam_role.lambda_setup.arn
  filename         = data.archive_file.setup.output_path
  source_code_hash = data.archive_file.setup.output_base64sha256
  handler          = "setup.lambda_handler"
  runtime          = "python3.12"
  timeout          = 30

  vpc_config {
    subnet_ids         = local.subnet_ids
    security_group_ids = [aws_security_group.lambda_efs.id]
  }

  file_system_config {
    arn              = aws_efs_access_point.user_home.arn
    local_mount_path = "/mnt/home"
  }

  depends_on = [
    aws_efs_mount_target.sftp,
    aws_security_group_rule.efs_from_lambda,
  ]

  tags = {
    Name = "${var.project_name}-sftp-setup"
  }
}

resource "aws_lambda_invocation" "bootstrap_home" {
  function_name   = aws_lambda_function.setup.function_name
  input           = jsonencode({})
  lifecycle_scope = "CREATE_ONLY"

  triggers = {
    access_point = aws_efs_access_point.user_home.id
  }
}
