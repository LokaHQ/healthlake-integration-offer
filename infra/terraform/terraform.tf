terraform {
  # 1.11 is the first version with write-only arguments, which keep the database password out of state.
  required_version = ">= 1.11"

  required_providers {
    # Zips the Lambda function.
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    # The aws provider has no HealthLake data store or Kinesis channel resource.
    awscc = {
      source  = "hashicorp/awscc"
      version = "~> 1.112"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.9"
    }
    # Waits for a new IAM policy to take effect.
    time = {
      source  = "hashicorp/time"
      version = "~> 0.13"
    }
  }

  # State is local and gitignored: one operator, one short-lived sandbox.
}
