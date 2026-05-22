# ---------- S3 storage backing the SFTP server ----------

resource "aws_s3_bucket" "sftp" {
  bucket = "${var.project_name}-sftp-${random_id.suffix.hex}"

  tags = {
    Name = "${var.project_name}-sftp"
  }
}

resource "aws_s3_bucket_public_access_block" "sftp" {
  bucket                  = aws_s3_bucket.sftp.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "sftp" {
  bucket = aws_s3_bucket.sftp.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "sftp" {
  bucket = aws_s3_bucket.sftp.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# ---------- IAM role assumed by Transfer Family for SFTP sessions ----------
# A single role shared by every user. It grants access to the home/ area of the
# bucket; the per-session scope-down policy in idp.tf then narrows each session
# to that user's own home/<username>/ prefix. One role + N session policies
# avoids the per-account IAM role limit and scales to thousands of users.

resource "aws_iam_role" "sftp_user" {
  name = "${var.project_name}-sftp-user-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "transfer.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "sftp_user_s3" {
  name = "${var.project_name}-sftp-s3-access"
  role = aws_iam_role.sftp_user.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListBucket"
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketLocation"]
        Resource = aws_s3_bucket.sftp.arn
      },
      {
        Sid    = "ObjectAccess"
        Effect = "Allow"
        Action = [
          "s3:PutObject",
          "s3:GetObject",
          "s3:DeleteObject",
          "s3:GetObjectVersion",
          "s3:GetObjectAttributes",
        ]
        Resource = "${aws_s3_bucket.sftp.arn}/home/*"
      },
    ]
  })
}
