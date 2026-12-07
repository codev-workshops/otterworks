# Archive bucket for old event, report and audit exports. No lifecycle rules yet.
# Off by default; set enable_finops_demo_s3_archive = true to create it.

resource "aws_s3_bucket" "archive" {
  count = var.enable_finops_demo_s3_archive ? 1 : 0

  bucket        = var.archive_bucket_name
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "archive" {
  count = var.enable_finops_demo_s3_archive ? 1 : 0

  bucket                  = aws_s3_bucket.archive[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
