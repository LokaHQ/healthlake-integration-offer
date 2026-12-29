# Streaming tables: one Iceberg table in S3 Tables for each source table, with every change as a row.
#
#   shared stream -> router Lambda -> one stream per table -> channel -> streaming table
#
# A stream can feed only one streaming table, and only in on-demand mode. The shared stream stays
# as it is, because it keeps all of a patient's changes in order for HealthLake.
# This is an append-only copy that arrives minutes later. It is not on the path to HealthLake.

locals {
  table_bucket_name = "${local.name_prefix}-tables"

  # Built from its name, because the key policy and the bucket need each other.
  table_bucket_arn = "arn:aws:s3tables:${var.region}:${local.account_id}:bucket/${local.table_bucket_name}"

  # What S3 puts in the KMS encryption context when these buckets are written to.
  streaming_tables_kms_context = [
    local.table_bucket_arn,
    "${local.table_bucket_arn}/*",
    aws_s3_bucket.archive.arn, # the archive bucket uses an S3 Bucket Key
    "${aws_s3_bucket.archive.arn}/*",
  ]
}

resource "aws_s3tables_table_bucket" "changes" {
  name          = local.table_bucket_name
  force_destroy = true

  encryption_configuration = {
    sse_algorithm = "aws:kms"
    kms_key_arn   = aws_kms_key.healthlake.arn
  }
}

# --- One stream and one schema per table ---

resource "aws_kinesis_stream" "table" {
  for_each = var.streaming_tables

  name             = "${local.name_prefix}-table-${replace(each.key, "_", "-")}"
  retention_period = 24

  # Channels don't accept streams encrypted with the AWS managed key.
  encryption_type = "KMS"
  kms_key_id      = aws_kms_key.healthlake.arn

  stream_mode_details {
    stream_mode = "ON_DEMAND"
  }
}

resource "aws_glue_registry" "changes" {
  registry_name = "${local.name_prefix}-changes"
}

# Generated from sql/01_schema.sql by src/build_stream_schemas.py.
resource "aws_glue_schema" "table" {
  for_each = var.streaming_tables

  schema_name       = each.key
  registry_arn      = aws_glue_registry.changes.arn
  data_format       = "JSON"
  compatibility     = "NONE"
  schema_definition = file("${path.module}/schemas/${each.key}.json")
}

# --- Role the channels assume to read the streams and write the tables ---

data "aws_iam_policy_document" "channel_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["kinesis.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:kinesis:${var.region}:${local.account_id}:channel/*"]
    }
  }
}

data "aws_iam_policy_document" "channel" {
  statement {
    sid = "WriteTables"
    actions = [
      "s3tables:CreateNamespace",
      "s3tables:CreateTable",
      "s3tables:GetTable",
      "s3tables:GetTableBucket",
      "s3tables:GetTableData",
      "s3tables:GetTableMetadataLocation",
      "s3tables:PutTableData",
      "s3tables:PutTableEncryption",
      "s3tables:PutTableRecordExpirationConfiguration",
      "s3tables:TagResource",
      "s3tables:UpdateTableMetadataLocation",
    ]
    resources = [local.table_bucket_arn, "${local.table_bucket_arn}/table/*"]
  }

  statement {
    sid       = "WriteRejectedRecords"
    actions   = ["s3:ListBucket", "s3:ListBucketMultipartUploads", "s3:PutObject"]
    resources = [aws_s3_bucket.archive.arn, "${aws_s3_bucket.archive.arn}/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:ResourceAccount"
      values   = [local.account_id]
    }
  }

  statement {
    sid     = "ReadSchemas"
    actions = ["glue:GetSchemaVersion"]
    resources = [
      aws_glue_registry.changes.arn,
      "arn:aws:glue:${var.region}:${local.account_id}:schema/${aws_glue_registry.changes.registry_name}/*",
    ]
  }

  # Kinesis checks the key when a channel is created, and decrypts the streams with it.
  statement {
    sid       = "UseKeyThroughKinesis"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.healthlake.arn]

    condition {
      test     = "StringEqualsIfExists"
      variable = "kms:ViaService"
      values   = ["kinesis.${var.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "UseKeyThroughS3"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.healthlake.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${var.region}.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:aws:s3:arn"
      values   = local.streaming_tables_kms_context
    }
  }

  statement {
    sid       = "ReadKeyThroughS3Tables"
    actions   = ["kms:DescribeKey"]
    resources = [aws_kms_key.healthlake.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3tables.${var.region}.amazonaws.com"]
    }
  }

  # AWS's documented policy leaves out DescribeLogStreams, but creating a channel fails without it.
  statement {
    sid = "WriteLogs"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:DescribeLogStreams",
      "logs:PutLogEvents",
    ]
    resources = [aws_cloudwatch_log_group.channel.arn, "${aws_cloudwatch_log_group.channel.arn}:*"]
  }
}

resource "aws_iam_role" "channel" {
  name               = "${local.name_prefix}-streaming-tables"
  assume_role_policy = data.aws_iam_policy_document.channel_trust.json
}

resource "aws_iam_role_policy" "channel" {
  name   = "deliver-changes"
  role   = aws_iam_role.channel.id
  policy = data.aws_iam_policy_document.channel.json
}

# Creating a channel tests the role at once, and IAM changes take a few seconds to take effect.
resource "time_sleep" "channel_role" {
  create_duration = "20s"
  triggers        = { policy = aws_iam_role_policy.channel.policy }
}

resource "aws_cloudwatch_log_group" "channel" {
  name              = "/aws/kinesis/${local.name_prefix}-streaming-tables"
  retention_in_days = 14
}

resource "aws_cloudwatch_log_stream" "channel" {
  for_each = var.streaming_tables

  name           = each.key
  log_group_name = aws_cloudwatch_log_group.channel.name
}

# --- Channels: each one creates its table and keeps it up to date ---

resource "awscc_kinesis_channel" "table" {
  for_each = var.streaming_tables

  channel_name               = "${local.name_prefix}-${replace(each.key, "_", "-")}"
  service_execution_role_arn = aws_iam_role.channel.arn

  stream_configuration_list = [{
    stream_arn = aws_kinesis_stream.table[each.key].arn
    record_configuration = {
      record_format_type = "JSON"
      gsr_schema_arn     = aws_glue_schema.table[each.key].arn
    }
  }]

  s3_tables_destination_configuration = {
    data_freshness_in_seconds = 300 # the minimum

    s3_tables_configuration_list = [{
      table_bucket_arn = aws_s3tables_table_bucket.changes.arn
      namespace        = "prior_auth_changes"
      table_name       = each.key
      compression_type = "ZSTD"
      partition_spec = {
        partition_fields = [{ source_name = "cdc_commit_ts", transform = "TIME_HOUR" }]
      }
    }]

    dead_letter_queue_s3_configuration = {
      bucket_arn            = aws_s3_bucket.archive.arn
      expected_bucket_owner = local.account_id
      error_output_prefix   = "streaming-tables-errors/${each.key}/"
    }
  }

  encryption_configuration = {
    encryption_type = "KMS"
    key_id          = aws_kms_key.healthlake.arn
  }

  logging_configuration = {
    cloudwatch_logs = {
      enabled         = true
      log_group_name  = aws_cloudwatch_log_group.channel.name
      log_stream_name = aws_cloudwatch_log_stream.channel[each.key].name
    }
  }

  tags = [for key, value in local.tags : { key = key, value = value }]

  # A new schema definition keeps the same ARN, but a channel only reads it when it is created.
  lifecycle {
    replace_triggered_by = [aws_glue_schema.table[each.key].schema_definition]
  }

  depends_on = [time_sleep.channel_role]
}

# --- Router: copies each change to the stream of its table ---

data "archive_file" "router" {
  type        = "zip"
  output_path = "${path.module}/build/route_changes.zip"

  source {
    filename = "route_changes.py"
    content  = file("${path.module}/../../src/route_changes.py")
  }

  dynamic "source" {
    for_each = var.streaming_tables

    content {
      filename = "schemas/${source.value}.json"
      content  = file("${path.module}/schemas/${source.value}.json")
    }
  }
}

data "aws_iam_policy_document" "lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "router" {
  statement {
    sid = "ReadChanges"
    actions = [
      "kinesis:DescribeStream",
      "kinesis:DescribeStreamSummary",
      "kinesis:GetRecords",
      "kinesis:GetShardIterator",
      "kinesis:ListShards",
    ]
    resources = [aws_kinesis_stream.cdc.arn]
  }

  statement {
    sid       = "WriteTableStreams"
    actions   = ["kinesis:PutRecords"]
    resources = ["arn:aws:kinesis:${var.region}:${local.account_id}:stream/${local.name_prefix}-table-*"]
  }

  statement {
    sid       = "EncryptTableStreams"
    actions   = ["kms:GenerateDataKey"]
    resources = [aws_kms_key.healthlake.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["kinesis.${var.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "KeepBadRecords"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.dead_letter.arn]
  }

  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.router.arn}:*"]
  }
}

resource "aws_iam_role" "router" {
  name               = "${local.name_prefix}-router"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

resource "aws_iam_role_policy" "router" {
  name   = "route-changes"
  role   = aws_iam_role.router.id
  policy = data.aws_iam_policy_document.router.json
}

resource "aws_cloudwatch_log_group" "router" {
  name              = "/aws/lambda/${local.name_prefix}-router"
  retention_in_days = 14
}

# Outside the VPC, because it only calls AWS services.
resource "aws_lambda_function" "router" {
  function_name    = "${local.name_prefix}-router"
  description      = "Copies each database change to the stream of its table"
  role             = aws_iam_role.router.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "route_changes.handler"
  filename         = data.archive_file.router.output_path
  source_code_hash = data.archive_file.router.output_base64sha256
  memory_size      = 256
  timeout          = 60

  environment {
    variables = {
      DEAD_LETTER_URL = aws_sqs_queue.dead_letter.url
      TABLE_STREAMS   = jsonencode({ for table, stream in aws_kinesis_stream.table : table => stream.name })
    }
  }

  depends_on = [aws_cloudwatch_log_group.router, aws_iam_role_policy.router]
}

# Retries a failed batch until its records expire. Records that can never succeed don't get here:
# the function sends them to the dead-letter queue itself.
resource "aws_lambda_event_source_mapping" "router" {
  event_source_arn                   = aws_kinesis_stream.cdc.arn
  function_name                      = aws_lambda_function.router.arn
  starting_position                  = "TRIM_HORIZON"
  batch_size                         = 500
  maximum_batching_window_in_seconds = 5

  # Channels deliver only what arrives after they become active, so start routing after that.
  depends_on = [awscc_kinesis_channel.table]
}
