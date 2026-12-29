# Athena access to the streaming tables.

# Makes every S3 table bucket in the account and Region visible to Athena, under the fixed name
# s3tablescatalog. Only one can exist, so set create_s3_tables_catalog to false if it's already there.
resource "aws_glue_catalog" "s3_tables" {
  count = var.create_s3_tables_catalog ? 1 : 0

  name                                  = "s3tablescatalog"
  description                           = "S3 table buckets of this account and Region"
  allow_full_table_external_data_access = "True"

  federated_catalog {
    connection_name = "aws:s3tables"
    identifier      = "arn:aws:s3tables:${var.region}:${local.account_id}:bucket/*"
  }

  # Access is decided by IAM policies, not by Lake Formation grants.
  create_database_default_permissions {
    permissions = ["ALL"]

    principal {
      data_lake_principal_identifier = "IAM_ALLOWED_PRINCIPALS"
    }
  }

  create_table_default_permissions {
    permissions = ["ALL"]

    principal {
      data_lake_principal_identifier = "IAM_ALLOWED_PRINCIPALS"
    }
  }
}

resource "aws_athena_workgroup" "changes" {
  name          = "${local.name_prefix}-changes"
  description   = "Queries on the streaming tables"
  force_destroy = true

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true

    # Stops a query that would scan more than 10 GB. Athena bills by data scanned.
    bytes_scanned_cutoff_per_query = 10737418240

    engine_version {
      selected_engine_version = "Athena engine version 3"
    }

    # Athena stores the results, encrypted, and deletes them after 24 hours.
    managed_query_results_configuration {
      enabled = true
    }
  }
}
