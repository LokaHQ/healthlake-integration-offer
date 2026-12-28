# The stream that carries database changes, and the queue for records that fail for good.

resource "aws_kinesis_stream" "cdc" {
  name             = "${local.name_prefix}-changes"
  shard_count      = var.kinesis_shard_count
  retention_period = var.kinesis_retention_hours
  encryption_type  = "KMS"
  kms_key_id       = "alias/aws/kinesis"

  stream_mode_details {
    stream_mode = "PROVISIONED"
  }
}

# Records that can never be converted or loaded, with their payload.
resource "aws_sqs_queue" "dead_letter" {
  name                      = "${local.name_prefix}-dead-letter"
  message_retention_seconds = 1209600 # 14 days, the maximum
  sqs_managed_sse_enabled   = true
}
