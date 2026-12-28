# Not used yet: uncomment when adding the FHIR data store. Its key is in dta.tf.

# # --- FHIR data store: bills by the hour from creation until it is destroyed ---
#
# resource "awscc_healthlake_fhir_datastore" "main" {
#   datastore_name         = local.name_prefix
#   datastore_type_version = "R4"
#
#   sse_configuration = {
#     kms_encryption_config = {
#       cmk_type   = "CUSTOMER_MANAGED_KMS_KEY"
#       kms_key_id = aws_kms_key.healthlake.arn
#     }
#   }
#
#   tags = [for key, value in local.tags : { key = key, value = value }]
# }
