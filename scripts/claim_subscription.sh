#!/usr/bin/env bash
# Create, check or delete the HealthLake Subscription that starts the write-back.
# Usage: AWS_PROFILE=<profile> scripts/claim_subscription.sh create|status|delete|test-claim
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF="$ROOT/infra/terraform"
out() { terraform -chdir="$TF" output -raw "$1"; }

export AWS_PROFILE="${AWS_PROFILE:-$(sed -nE 's/^aws_profile *= *"(.*)"/\1/p' "$TF/terraform.tfvars")}"
AWS_REGION="$(out region)"; export AWS_REGION
FHIR_ENDPOINT="$(out fhir_endpoint)"; export FHIR_ENDPOINT
EVENT_BUS_ARN="$(out subscription_event_bus_arn)"; export EVENT_BUS_ARN

uv run --project "$ROOT" "$ROOT/src/claim_subscription.py" "$@"
