# Loader: converts the changes on the shared stream with DTA and writes them to HealthLake.
# See docs/cdc_to_healthlake.md.

# The position of the last change written to each FHIR resource. It stops a replay from putting an
# old change over a newer one, and it remembers deleted resources, which HealthLake can't be asked for.
resource "aws_dynamodb_table" "positions" {
  name         = "${local.name_prefix}-positions"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "resource"

  attribute {
    name = "resource"
    type = "S"
  }
}

data "archive_file" "loader" {
  type        = "zip"
  output_path = "${path.module}/build/load_healthlake.zip"

  source {
    filename = "load_healthlake.py"
    content  = file("${path.module}/../../src/load_healthlake.py")
  }

  # Its column lists come from the same files as the streaming tables.
  dynamic "source" {
    for_each = toset(["coverage", "eligibility_request", "member", "prior_authorization"])

    content {
      filename = "schemas/${source.value}.json"
      content  = file("${path.module}/schemas/${source.value}.json")
    }
  }
}

data "aws_iam_policy_document" "loader" {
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
    sid       = "Convert"
    actions   = ["healthlake:TransformData"]
    resources = ["arn:aws:healthlake:${var.region}:${local.account_id}:dataTransformationProfile/${var.dta_profile_id}"]
  }

  statement {
    sid = "WriteFhir"
    actions = [
      "healthlake:CreateResource",
      "healthlake:DeleteResource",
      "healthlake:ProcessBundle",
      "healthlake:UpdateResource",
    ]
    resources = [awscc_healthlake_fhir_datastore.main.datastore_arn]
  }

  # HealthLake checks that the caller may use the data store's key.
  statement {
    sid       = "UseDataStoreKey"
    actions   = ["kms:Decrypt", "kms:DescribeKey", "kms:GenerateDataKey"]
    resources = [aws_kms_key.healthlake.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["healthlake.${var.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "TrackPositions"
    actions   = ["dynamodb:BatchGetItem", "dynamodb:PutItem"]
    resources = [aws_dynamodb_table.positions.arn]
  }

  statement {
    sid       = "KeepBadRecords"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.dead_letter.arn]
  }

  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.loader.arn}:*"]
  }
}

resource "aws_iam_role" "loader" {
  name               = "${local.name_prefix}-loader"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

resource "aws_iam_role_policy" "loader" {
  name   = "load-healthlake"
  role   = aws_iam_role.loader.id
  policy = data.aws_iam_policy_document.loader.json
}

resource "aws_cloudwatch_log_group" "loader" {
  name              = "/aws/lambda/${local.name_prefix}-loader"
  retention_in_days = 14
}

# Outside the VPC, because it only calls AWS services.
resource "aws_lambda_function" "loader" {
  function_name    = "${local.name_prefix}-loader"
  description      = "Converts database changes to FHIR with DTA and writes them to HealthLake"
  role             = aws_iam_role.loader.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "load_healthlake.handler"
  filename         = data.archive_file.loader.output_path
  source_code_hash = data.archive_file.loader.output_base64sha256
  memory_size      = 512
  timeout          = 300

  environment {
    variables = {
      DEAD_LETTER_URL = aws_sqs_queue.dead_letter.url
      DTA_PROFILE_ID  = var.dta_profile_id
      FHIR_ENDPOINT   = awscc_healthlake_fhir_datastore.main.datastore_endpoint
      POSITIONS_TABLE = aws_dynamodb_table.positions.name
    }
  }

  depends_on = [aws_cloudwatch_log_group.loader, aws_iam_role_policy.loader]
}

# One batch at a time per shard keeps each patient's changes in order. The window fills each
# TransformData call, which is limited to one per second.
resource "aws_lambda_event_source_mapping" "loader" {
  event_source_arn                   = aws_kinesis_stream.cdc.arn
  function_name                      = aws_lambda_function.loader.arn
  starting_position                  = "TRIM_HORIZON"
  batch_size                         = 200
  maximum_batching_window_in_seconds = 1
  parallelization_factor             = 1

  # The function sends bad records to the queue itself, so what fails here is an outage. Wait up to
  # 6 hours for it to end. After that Lambda skips the records and sends only their location.
  maximum_retry_attempts         = -1
  maximum_record_age_in_seconds  = 21600
  bisect_batch_on_function_error = true

  destination_config {
    on_failure {
      destination_arn = aws_sqs_queue.dead_letter.arn
    }
  }
}
