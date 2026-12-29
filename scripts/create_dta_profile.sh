#!/usr/bin/env bash
# Create the DTA profile from dta/profile, publish it, and print its id for terraform.tfvars.
# Needed once per account and Region. An account can have 20 profiles.
# Usage: AWS_PROFILE=<profile> AWS_REGION=us-east-1 scripts/create_dta_profile.sh [name]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME="${1:-healthlake-cdc-dev-prior-auth}"
: "${AWS_REGION:?Set AWS_REGION to the Region of the stack}"
SOURCE="$(python3 -c 'import json,sys; print(json.dumps({"ProfileMapping": {"ProfileMapping": {"mapping-config.yaml": open(sys.argv[1]).read()}}}))' \
  "$ROOT/dta/profile/mapping-config.yaml")"
ID="$(aws healthlake create-data-transformation-profile --source-format CSV --profile-name "$NAME" \
  --source "$SOURCE" --query ProfileId --output text)"
aws healthlake publish-data-transformation-profile --profile-id "$ID" --source-format CSV >/dev/null
echo "dta_profile_id = \"$ID\""
