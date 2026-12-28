# Not used yet: uncomment when adding change capture.

# # --- Account-level roles: DMS looks them up by these exact names ---
#
# data "aws_iam_policy_document" "dms_trust" {
#   statement {
#     actions = ["sts:AssumeRole"]
#
#     principals {
#       type        = "Service"
#       identifiers = ["dms.amazonaws.com"]
#     }
#   }
# }
#
# resource "aws_iam_role" "dms_vpc" {
#   name               = "dms-vpc-role"
#   assume_role_policy = data.aws_iam_policy_document.dms_trust.json
# }
#
# resource "aws_iam_role_policy_attachment" "dms_vpc" {
#   role       = aws_iam_role.dms_vpc.name
#   policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonDMSVPCManagementRole"
# }
#
# resource "aws_iam_role" "dms_logs" {
#   name               = "dms-cloudwatch-logs-role"
#   assume_role_policy = data.aws_iam_policy_document.dms_trust.json
# }
#
# resource "aws_iam_role_policy_attachment" "dms_logs" {
#   role       = aws_iam_role.dms_logs.name
#   policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonDMSCloudWatchLogsRole"
# }
#
# # --- Endpoint role: read the database secret, write to the stream ---
#
# data "aws_iam_policy_document" "dms_endpoint_trust" {
#   statement {
#     actions = ["sts:AssumeRole"]
#
#     # Reading a secret needs the regional principal; the Kinesis target uses the global one.
#     principals {
#       type        = "Service"
#       identifiers = ["dms.amazonaws.com", "dms.${var.region}.amazonaws.com"]
#     }
#
#     condition {
#       test     = "StringEquals"
#       variable = "aws:SourceAccount"
#       values   = [local.account_id]
#     }
#   }
# }
#
# data "aws_iam_policy_document" "dms_endpoint" {
#   statement {
#     sid       = "ReadDatabaseSecret"
#     actions   = ["secretsmanager:DescribeSecret", "secretsmanager:GetSecretValue"]
#     resources = [aws_secretsmanager_secret.database.arn]
#   }
#
#   statement {
#     sid       = "WriteChanges"
#     actions   = ["kinesis:DescribeStream", "kinesis:PutRecord", "kinesis:PutRecords"]
#     resources = [aws_kinesis_stream.cdc.arn]
#   }
# }
#
# resource "aws_iam_role" "dms_endpoint" {
#   name               = "${local.name_prefix}-dms-endpoint"
#   assume_role_policy = data.aws_iam_policy_document.dms_endpoint_trust.json
# }
#
# resource "aws_iam_role_policy" "dms_endpoint" {
#   name   = "endpoint-access"
#   role   = aws_iam_role.dms_endpoint.id
#   policy = data.aws_iam_policy_document.dms_endpoint.json
# }
#
# # --- Replication instance and endpoints ---
#
# resource "aws_dms_replication_subnet_group" "main" {
#   replication_subnet_group_id          = local.name_prefix
#   replication_subnet_group_description = "Private subnets for ${local.name_prefix}"
#   subnet_ids                           = [for subnet in aws_subnet.private : subnet.id]
#
#   depends_on = [aws_iam_role_policy_attachment.dms_vpc]
# }
#
# resource "aws_dms_replication_instance" "main" {
#   replication_instance_id     = local.name_prefix
#   replication_instance_class  = var.dms_instance_class
#   engine_version              = var.dms_engine_version
#   allocated_storage           = 20
#   availability_zone           = local.azs[0]
#   multi_az                    = false
#   publicly_accessible         = false
#   apply_immediately           = true
#   auto_minor_version_upgrade  = false
#   replication_subnet_group_id = aws_dms_replication_subnet_group.main.id
#   vpc_security_group_ids      = [aws_security_group.dms.id]
#
#   depends_on = [aws_iam_role_policy_attachment.dms_logs]
# }
#
# resource "aws_dms_endpoint" "source" {
#   endpoint_id                     = "${local.name_prefix}-source"
#   endpoint_type                   = "source"
#   engine_name                     = "postgres"
#   database_name                   = var.db_name
#   secrets_manager_arn             = aws_secretsmanager_secret.database.arn
#   secrets_manager_access_role_arn = aws_iam_role.dms_endpoint.arn
#   ssl_mode                        = "require" # RDS rejects plain connections from PostgreSQL 15 on
#
#   postgres_settings {
#     # pglogical doesn't support REPLICA IDENTITY FULL, which deletes are likely to need.
#     plugin_name = "test-decoding"
#
#     # Keeps the replication slot moving while the tables are idle, so WAL doesn't pile up.
#     heartbeat_enable = true
#   }
#
#   depends_on = [
#     aws_iam_role_policy.dms_endpoint,
#     aws_secretsmanager_secret_version.database,
#   ]
# }
#
# resource "aws_dms_endpoint" "target" {
#   endpoint_id   = "${local.name_prefix}-target"
#   endpoint_type = "target"
#   engine_name   = "kinesis"
#
#   kinesis_settings {
#     stream_arn              = aws_kinesis_stream.cdc.arn
#     service_access_role_arn = aws_iam_role.dms_endpoint.arn
#     message_format          = "json"
#
#     # Every write replaces a whole FHIR resource, so records must carry empty columns too.
#     include_null_and_empty = true
#
#     # Commit position and transaction id, for ordering and the replay version guard.
#     include_transaction_details = true
#     include_partition_value     = true
#   }
#
#   depends_on = [aws_iam_role_policy.dms_endpoint]
# }
#
# # --- Replication task ---
#
# locals {
#   cdc_table_names = sort(keys(var.cdc_tables))
#
#   selection_rules = [
#     for index, table in local.cdc_table_names : {
#       "rule-type"      = "selection"
#       "rule-id"        = tostring(index + 1)
#       "rule-name"      = "include-${table}"
#       "rule-action"    = "include"
#       "object-locator" = { "schema-name" = var.db_schema, "table-name" = table }
#     }
#   ]
#
#   # Partitions every table by patient id, so one patient's changes stay in order on one shard.
#   partition_rules = [
#     for index, table in local.cdc_table_names : {
#       "rule-type"         = "object-mapping"
#       "rule-id"           = tostring(1001 + index)
#       "rule-name"         = "partition-${table}"
#       "rule-action"       = "map-record-to-record"
#       "target-table-name" = table
#       "object-locator"    = { "schema-name" = var.db_schema, "table-name" = table }
#       "mapping-parameters" = {
#         "partition-key-type" = "attribute-name"
#         "partition-key-name" = "partition_patient_id"
#         "attribute-mappings" = [{
#           "target-attribute-name" = "partition_patient_id"
#           "attribute-type"        = "scalar"
#           "attribute-sub-type"    = "string"
#           "value"                 = "$${${var.cdc_tables[table]}}"
#         }]
#       }
#     }
#   ]
# }
#
# resource "aws_cloudwatch_log_group" "dms" {
#   name              = "dms-tasks-${local.name_prefix}"
#   retention_in_days = 14
# }
#
# # Created stopped. Start it once the tables exist and the initial load is planned.
# resource "aws_dms_replication_task" "cdc" {
#   count = length(var.cdc_tables) > 0 ? 1 : 0
#
#   replication_task_id      = "${local.name_prefix}-cdc"
#   migration_type           = var.dms_migration_type
#   replication_instance_arn = aws_dms_replication_instance.main.replication_instance_arn
#   source_endpoint_arn      = aws_dms_endpoint.source.endpoint_arn
#   target_endpoint_arn      = aws_dms_endpoint.target.endpoint_arn
#   start_replication_task   = false
#
#   table_mappings = jsonencode({
#     rules = concat(local.selection_rules, local.partition_rules)
#   })
#
#   replication_task_settings = jsonencode({
#     Logging = { EnableLogging = true }
#   })
#
#   depends_on = [
#     aws_cloudwatch_log_group.dms,
#     aws_vpc_endpoint.interface,
#     aws_vpc_security_group_ingress_rule.database,
#   ]
# }
