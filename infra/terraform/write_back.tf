# Write-back: prior authorization requests that arrive in HealthLake go to the source database.
# See docs/healthlake_to_postgres.md.
#
#   HealthLake Subscription -> event bus -> queue -> function -> PostgreSQL
#
# The Subscription is a FHIR resource, so scripts/claim_subscription.sh creates it after the apply.

# --- Event bus: HealthLake only accepts one with the same key as the data store ---

resource "aws_cloudwatch_event_bus" "subscriptions" {
  name               = "${local.name_prefix}-subscriptions"
  description        = "HealthLake Subscription notifications"
  kms_key_identifier = aws_kms_key.healthlake.arn
}

data "aws_iam_policy_document" "subscription_bus" {
  statement {
    sid       = "HealthLakeSendsNotifications"
    actions   = ["events:PutEvents"]
    resources = [aws_cloudwatch_event_bus.subscriptions.arn]

    principals {
      type        = "Service"
      identifiers = ["healthlake.amazonaws.com"]
    }
  }
}

resource "aws_cloudwatch_event_bus_policy" "subscriptions" {
  event_bus_name = aws_cloudwatch_event_bus.subscriptions.name
  policy         = data.aws_iam_policy_document.subscription_bus.json
}

resource "aws_cloudwatch_event_rule" "subscriptions" {
  name           = "${local.name_prefix}-subscriptions"
  description    = "HealthLake Subscription notifications"
  event_bus_name = aws_cloudwatch_event_bus.subscriptions.name

  # The source is "healthlake" for Subscriptions. "aws.healthlake" is for service events.
  # Don't filter on the account: HealthLake's notifications carry its own account ID, not ours.
  event_pattern = jsonencode({
    source      = ["healthlake"]
    detail-type = ["FHIR Subscription Notification"]
  })
}

resource "aws_cloudwatch_event_target" "write_back" {
  rule           = aws_cloudwatch_event_rule.subscriptions.name
  event_bus_name = aws_cloudwatch_event_bus.subscriptions.name
  arn            = aws_sqs_queue.write_back.arn

  dead_letter_config {
    arn = aws_sqs_queue.write_back_dead_letter.arn
  }
}

# --- Queue: holds notifications while the database is busy or down, and retries them ---

resource "aws_sqs_queue" "write_back" {
  name                       = "${local.name_prefix}-write-back"
  message_retention_seconds  = 1209600 # 14 days, the maximum
  visibility_timeout_seconds = 360     # 6 times the function's timeout
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.write_back_dead_letter.arn
    maxReceiveCount     = 5
  })
}

resource "aws_sqs_queue" "write_back_dead_letter" {
  name                      = "${local.name_prefix}-write-back-dead-letter"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}

data "aws_iam_policy_document" "write_back_queue" {
  for_each = {
    main        = aws_sqs_queue.write_back
    dead_letter = aws_sqs_queue.write_back_dead_letter
  }

  statement {
    sid       = "EventBridgeSendsNotifications"
    actions   = ["sqs:SendMessage"]
    resources = [each.value.arn]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.subscriptions.arn]
    }
  }
}

resource "aws_sqs_queue_policy" "write_back" {
  for_each = {
    main        = aws_sqs_queue.write_back.url
    dead_letter = aws_sqs_queue.write_back_dead_letter.url
  }

  queue_url = each.value
  policy    = data.aws_iam_policy_document.write_back_queue[each.key].json
}

# --- Function: off by default, see var.write_back_function ---
# Until it can be deployed, scripts/run_write_back.sh runs the same code on your machine.

data "archive_file" "write_back" {
  count = var.write_back_function ? 1 : 0

  type        = "zip"
  source_dir  = "${path.module}/build/write_back" # made by scripts/build_write_back.sh
  output_path = "${path.module}/build/write_back.zip"
}

data "aws_iam_policy_document" "write_back" {
  statement {
    sid       = "ReadNotifications"
    actions   = ["sqs:DeleteMessage", "sqs:GetQueueAttributes", "sqs:ReceiveMessage"]
    resources = [aws_sqs_queue.write_back.arn]
  }

  statement {
    sid       = "ReadClaims"
    actions   = ["healthlake:ReadResource"]
    resources = [awscc_healthlake_fhir_datastore.main.datastore_arn]
  }

  # HealthLake checks that the caller may use the data store's key.
  statement {
    sid       = "UseDataStoreKey"
    actions   = ["kms:Decrypt", "kms:DescribeKey"]
    resources = [aws_kms_key.healthlake.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["healthlake.${var.region}.amazonaws.com"]
    }
  }

  # Signs in as this one database user, whose rights are in sql/05_write_back.sql.
  statement {
    sid       = "SignInToDatabase"
    actions   = ["rds-db:connect"]
    resources = ["arn:aws:rds-db:${var.region}:${local.account_id}:dbuser:${aws_db_instance.main.resource_id}/write_back"]
  }

  # Lambda uses these to connect the function to the VPC. They don't work with narrower resources.
  statement {
    sid = "ConnectToVpc"
    actions = [
      "ec2:AssignPrivateIpAddresses",
      "ec2:CreateNetworkInterface",
      "ec2:DeleteNetworkInterface",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeSubnets",
      "ec2:UnassignPrivateIpAddresses",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.write_back.arn}:*"]
  }
}

resource "aws_iam_role" "write_back" {
  name               = "${local.name_prefix}-write-back"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

resource "aws_iam_role_policy" "write_back" {
  name   = "write-back"
  role   = aws_iam_role.write_back.id
  policy = data.aws_iam_policy_document.write_back.json
}

resource "aws_cloudwatch_log_group" "write_back" {
  name              = "/aws/lambda/${local.name_prefix}-write-back"
  retention_in_days = 14
}

resource "aws_lambda_function" "write_back" {
  count = var.write_back_function ? 1 : 0

  function_name    = "${local.name_prefix}-write-back"
  description      = "Writes prior authorization requests from HealthLake to the source database"
  role             = aws_iam_role.write_back.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "write_back.handler"
  filename         = data.archive_file.write_back[0].output_path
  source_code_hash = data.archive_file.write_back[0].output_base64sha256
  memory_size      = 512
  timeout          = 60

  environment {
    variables = {
      DB_HOST       = aws_db_instance.main.address
      DB_NAME       = aws_db_instance.main.db_name
      DB_PORT       = aws_db_instance.main.port
      FHIR_ENDPOINT = awscc_healthlake_fhir_datastore.main.datastore_endpoint
    }
  }

  # One zone, the one with the database and the VPC endpoints.
  vpc_config {
    subnet_ids         = [aws_subnet.private[local.azs[0]].id]
    security_group_ids = [aws_security_group.database_client.id]
  }

  depends_on = [aws_iam_role_policy.write_back, aws_vpc_endpoint.interface]
}

# At most two at a time, so a burst of requests can't overload the source database.
resource "aws_lambda_event_source_mapping" "write_back" {
  count = var.write_back_function ? 1 : 0

  event_source_arn        = aws_sqs_queue.write_back.arn
  function_name           = aws_lambda_function.write_back[0].arn
  batch_size              = 10
  function_response_types = ["ReportBatchItemFailures"]

  scaling_config {
    maximum_concurrency = 2
  }
}
