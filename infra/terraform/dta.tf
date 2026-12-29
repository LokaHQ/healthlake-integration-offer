# Storage, key and role for the HealthLake Data Transformation Agent (DTA).

# --- KMS key for the data store and DTA job output, which requires a customer managed key ---

data "aws_iam_policy_document" "kms" {
  statement {
    sid       = "AccountAdministers"
    actions   = ["kms:*"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.account_id}:root"]
    }
  }

  # HealthLake also checks this policy before it activates a Subscription, whose event bus must use
  # this key (see write_back.tf). It refused a version that limited EventBridge to that bus, so this
  # is the statement from the HealthLake documentation.
  statement {
    sid       = "HealthLakeAndEventBridgeUseTheKey"
    actions   = ["kms:Decrypt", "kms:DescribeKey", "kms:GenerateDataKey*"]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com", "healthlake.amazonaws.com"]
    }
  }

  # S3 Tables needs this to create encrypted tables and compact them. See streaming_tables.tf.
  statement {
    sid       = "S3TablesMaintainsTheTables"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["maintenance.s3tables.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:aws:s3:arn"
      values   = ["${local.table_bucket_arn}/*"]
    }
  }
}

resource "aws_kms_key" "healthlake" {
  description             = "${local.name_prefix} HealthLake data store and DTA output"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  policy                  = data.aws_iam_policy_document.kms.json
}

resource "aws_kms_alias" "healthlake" {
  name          = "alias/${local.name_prefix}-healthlake"
  target_key_id = aws_kms_key.healthlake.key_id
}

# --- Buckets for the initial load: CSV files in, DTA job results out ---

resource "aws_s3_bucket" "dta" {
  for_each = toset(["source", "output"])

  # Bucket names are global; the account ID makes them unique.
  bucket        = "${local.name_prefix}-${local.account_id}-${each.key}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "dta" {
  for_each = aws_s3_bucket.dta

  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "dta" {
  for_each = aws_s3_bucket.dta

  bucket = each.value.id

  rule {
    bucket_key_enabled = true

    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.healthlake.arn
    }
  }
}

data "aws_iam_policy_document" "dta_bucket" {
  for_each = aws_s3_bucket.dta

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [each.value.arn, "${each.value.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "dta" {
  for_each = aws_s3_bucket.dta

  bucket = each.value.id
  policy = data.aws_iam_policy_document.dta_bucket[each.key].json

  depends_on = [aws_s3_bucket_public_access_block.dta]
}

# --- Role HealthLake assumes for DTA jobs and FHIR imports ---

data "aws_iam_policy_document" "dta_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["healthlake.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

data "aws_iam_policy_document" "dta_access" {
  statement {
    sid = "InspectBuckets"
    actions = [
      "s3:GetBucketPublicAccessBlock",
      "s3:GetEncryptionConfiguration",
      "s3:ListBucket",
    ]
    resources = [for bucket in aws_s3_bucket.dta : bucket.arn]
  }

  statement {
    sid       = "ReadSource"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.dta["source"].arn}/*"]
  }

  statement {
    sid       = "WriteOutput"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["${aws_s3_bucket.dta["output"].arn}/*"]
  }

  statement {
    sid       = "UseKey"
    actions   = ["kms:Decrypt", "kms:DescribeKey", "kms:GenerateDataKey"]
    resources = [aws_kms_key.healthlake.arn]
  }
}

resource "aws_iam_role" "dta" {
  name               = "${local.name_prefix}-dta-data-access"
  assume_role_policy = data.aws_iam_policy_document.dta_trust.json
}

resource "aws_iam_role_policy" "dta" {
  name   = "data-access"
  role   = aws_iam_role.dta.id
  policy = data.aws_iam_policy_document.dta_access.json
}
