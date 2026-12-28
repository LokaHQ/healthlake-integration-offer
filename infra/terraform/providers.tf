provider "aws" {
  region  = var.region
  profile = var.aws_profile

  # Stops a run that is signed in to the wrong account.
  allowed_account_ids = [var.aws_account_id]

  default_tags {
    tags = local.tags
  }
}

# provider "awscc" {
#   region  = var.region
#   profile = var.aws_profile
# }
