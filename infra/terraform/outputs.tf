output "archive_bucket" {
  description = "Bucket with the raw change history."
  value       = aws_s3_bucket.archive.bucket
}

output "athena_workgroup" {
  description = "Athena workgroup for queries on the streaming tables."
  value       = aws_athena_workgroup.changes.name
}

output "cdc_stream_name" {
  description = "Kinesis stream that carries the database changes."
  value       = aws_kinesis_stream.cdc.name
}

output "bastion_instance_id" {
  description = "Bastion used to reach the database. See scripts/with_rds.sh."
  value       = aws_instance.bastion.id
}

output "database_client_security_group_id" {
  description = "Security group to attach to anything that needs to reach the database."
  value       = aws_security_group.database_client.id
}

output "database_endpoint" {
  description = "Source database host and port."
  value       = aws_db_instance.main.endpoint
}

output "database_secret_arn" {
  description = "Secret with the source database credentials."
  value       = aws_secretsmanager_secret.database.arn
}

output "dead_letter_queue_url" {
  description = "Queue for records that can't be converted or loaded."
  value       = aws_sqs_queue.dead_letter.url
}

# output "dms_task_arn" {
#   description = "DMS replication task, or null until cdc_tables is set."
#   value       = one(aws_dms_replication_task.cdc[*].replication_task_arn)
# }

output "dta_buckets" {
  description = "Buckets for the initial load, by purpose."
  value       = { for purpose, bucket in aws_s3_bucket.dta : purpose => bucket.bucket }
}

output "dta_role_arn" {
  description = "Data access role for DTA jobs and FHIR imports."
  value       = aws_iam_role.dta.arn
}

output "fhir_endpoint" {
  description = "Base URL of the HealthLake FHIR API."
  value       = awscc_healthlake_fhir_datastore.main.datastore_endpoint
}

output "healthlake_datastore_id" {
  description = "HealthLake data store ID."
  value       = awscc_healthlake_fhir_datastore.main.datastore_id
}

output "healthlake_kms_key_arn" {
  description = "Key for the data store and DTA job output."
  value       = aws_kms_key.healthlake.arn
}

output "database_name" {
  description = "Name of the source database."
  value       = aws_db_instance.main.db_name
}

output "private_subnet_ids" {
  description = "Private subnets, for resources such as a Lambda function."
  value       = [for subnet in aws_subnet.private : subnet.id]
}

output "subscription_event_bus_arn" {
  description = "Event bus that gets the HealthLake Subscription notifications. See scripts/claim_subscription.sh."
  value       = aws_cloudwatch_event_bus.subscriptions.arn
}

output "table_bucket_arn" {
  description = "S3 table bucket with the streaming tables."
  value       = aws_s3tables_table_bucket.changes.arn
}

output "region" {
  description = "AWS Region of the stack."
  value       = var.region
}

output "vpc_id" {
  description = "VPC that holds the database and DMS."
  value       = aws_vpc.main.id
}

output "write_back_dead_letter_queue_url" {
  description = "Queue for notifications that could not be written back to the database."
  value       = aws_sqs_queue.write_back_dead_letter.url
}

output "write_back_queue_url" {
  description = "Queue of HealthLake notifications to write back to the database."
  value       = aws_sqs_queue.write_back.url
}
