variable "aws_account_id" {
  description = "AWS account to deploy to. Set it in terraform.tfvars (gitignored), never here."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "The account ID must be 12 digits."
  }
}

variable "aws_profile" {
  description = "AWS CLI profile to deploy with. Set it in terraform.tfvars (gitignored), never here."
  type        = string
}

# variable "cdc_tables" {
#   description = "Tables to replicate, as table name => column holding the patient id (the Kinesis partition key). The DMS task is created only when this is not empty."
#   type        = map(string)
#   default = {
#     coverage             = "member_id"
#     decision             = "member_id"
#     eligibility_request  = "member_id"
#     eligibility_response = "member_id"
#     member               = "member_id"
#     prior_authorization  = "member_id"
#   }
# }

variable "create_s3_tables_catalog" {
  description = "Create the Glue catalog that Athena needs to see S3 table buckets. An account and Region can have only one, so set it to false if s3tablescatalog already exists."
  type        = bool
  default     = true
}

variable "db_allocated_storage" {
  description = "Source database storage in GiB."
  type        = number
  default     = 20
}

variable "db_engine_version" {
  description = "PostgreSQL major version of the source database. Must be supported as a source by dms_engine_version."
  type        = string
  default     = "17"
}

variable "db_instance_class" {
  description = "Instance class of the source database."
  type        = string
  default     = "db.t4g.medium"
}

variable "db_name" {
  description = "Name of the source database."
  type        = string
  default     = "healthcare"
}

variable "db_password_version" {
  description = "Increase by one to generate a new database password."
  type        = number
  default     = 1
}

# variable "db_schema" {
#   description = "PostgreSQL schema that holds the replicated tables."
#   type        = string
#   default     = "prior_auth"
# }

variable "db_username" {
  description = "Master user of the source database. DMS also connects as this user."
  type        = string
  default     = "healthcare_admin"
}

# variable "dms_engine_version" {
#   description = "DMS replication engine version."
#   type        = string
#   default     = "3.6.1"
# }

# variable "dms_instance_class" {
#   description = "DMS replication instance class."
#   type        = string
#   default     = "dms.t3.small"
# }

# variable "dms_migration_type" {
#   description = "cdc streams changes only. full-load-and-cdc also sends the existing rows through Kinesis first."
#   type        = string
#   default     = "cdc"
#
#   validation {
#     condition     = contains(["cdc", "full-load-and-cdc"], var.dms_migration_type)
#     error_message = "The migration type must be cdc or full-load-and-cdc."
#   }
# }

variable "dta_profile_id" {
  description = "DTA profile that converts streamed changes. TransformData uses its draft, so keep the draft identical to dta/profile. Set it in terraform.tfvars."
  type        = string
}

variable "environment" {
  description = "Environment name, used in resource names and tags."
  type        = string
  default     = "dev"
}

variable "kinesis_retention_hours" {
  description = "How long the stream keeps records, in hours. This is the replay window."
  type        = number
  default     = 24
}

variable "kinesis_shard_count" {
  description = "Number of shards. Each one adds a concurrent TransformData caller, and the default quota is 1 call per second."
  type        = number
  default     = 1
}

variable "project_name" {
  description = "Project name, used in resource names and tags."
  type        = string
  default     = "healthlake-cdc"
}

variable "region" {
  description = "AWS Region. It must offer HealthLake and the Data Transformation Agent."
  type        = string
  default     = "us-east-1"
}

variable "streaming_tables" {
  description = "Source tables that get a streaming table. Each one adds an on-demand stream, billed by the hour. Use [] for none."
  type        = set(string)
  default = [
    "coverage",
    "decision",
    "eligibility_request",
    "eligibility_response",
    "member",
    "prior_authorization",
  ]
}

variable "vpc_cidr" {
  description = "CIDR block of the VPC."
  type        = string
  default     = "10.20.0.0/16"
}

variable "write_back_function" {
  description = "Deploy the Lambda function that writes HealthLake Claims back to the database. It needs a network interface in the VPC, which an organization policy can block. Run scripts/build_write_back.sh first."
  type        = bool
  default     = false
}
