# One bucket for operational artefacts:
#   releases/          application bundles deployed to the instance
#   backups/           daily application state backups (SQLite snapshot, incident log, config)
#   incident-reports/  daily incident summary reports (Markdown)
resource "aws_s3_bucket" "ops" {
  bucket        = "${local.name}-ops-${local.account_id}-${local.region}"
  force_destroy = var.s3_force_destroy
}

resource "aws_s3_bucket_ownership_controls" "ops" {
  bucket = aws_s3_bucket.ops.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "ops" {
  bucket                  = aws_s3_bucket.ops.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "ops" {
  bucket = aws_s3_bucket.ops.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "ops" {
  bucket = aws_s3_bucket.ops.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "ops" {
  bucket = aws_s3_bucket.ops.id

  rule {
    id     = "backups"
    status = "Enabled"
    filter {
      prefix = "backups/"
    }
    transition {
      days          = 30
      storage_class = "STANDARD_IA"
    }
    expiration {
      days = var.backup_retention_days
    }
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }

  rule {
    id     = "releases"
    status = "Enabled"
    filter {
      prefix = "releases/"
    }
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }

  rule {
    id     = "incident-reports"
    status = "Enabled"
    filter {
      prefix = "incident-reports/"
    }
    transition {
      days          = 30
      storage_class = "STANDARD_IA"
    }
    expiration {
      days = 365
    }
  }

  rule {
    id     = "abort-incomplete-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.ops]
}

resource "aws_s3_bucket_policy" "ops" {
  bucket = aws_s3_bucket.ops.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.ops.arn, "${aws_s3_bucket.ops.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.ops]
}

# ---------------------------------------------------------------- release bundle
# The repo (minus Terraform and local artefacts) is zipped and uploaded; user_data pulls it on
# boot. scripts/deploy.sh uploads newer bundles to the same key and redeploys via SSM.
data "archive_file" "release" {
  type        = "zip"
  source_dir  = "${path.module}/.."
  output_path = "${path.module}/.build/release.zip"
  excludes = [
    "terraform", "terraform/**",
    ".git", ".git/**",
    ".github", ".github/**",
    "dist", "dist/**",
    "data", "data/**",
    "app/data", "app/data/**",
    "app/tests", "app/tests/**",
    "**/__pycache__/**",
    "**/.pytest_cache/**",
    ".venv", ".venv/**",
    ".local", ".local/**",
    ".env",
  ]
}

resource "aws_s3_object" "release" {
  bucket = aws_s3_bucket.ops.id
  key    = "releases/latest.zip"
  source = data.archive_file.release.output_path
  etag   = data.archive_file.release.output_md5

  depends_on = [aws_s3_bucket_server_side_encryption_configuration.ops]
}
