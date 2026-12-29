#!/usr/bin/env bash
# Initial load: convert the mock tables with the DTA profile and import them into HealthLake.
# Uses the profile's latest published version. Running it again replaces the same resources.
# Usage: AWS_PROFILE=<profile> scripts/load_healthlake.sh [mock_dir]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DATA_DIR="${1:-$ROOT/data/mock}"
TF="$ROOT/infra/terraform"
TABLES="member coverage prior_authorization eligibility_request"   # the tables in dta/profile
for t in $TABLES; do
  [[ -f "$DATA_DIR/$t.csv" ]] || { echo "Missing $DATA_DIR/$t.csv, run src/build_mock.py first" >&2; exit 1; }
done
out() { terraform -chdir="$TF" output -raw "$1"; }
bucket() { terraform -chdir="$TF" output -json dta_buckets | python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
setting() { sed -nE "s/^$1 *= *\"([^\"]*)\".*/\1/p" "$TF/terraform.tfvars"; }

export AWS_PROFILE="${AWS_PROFILE:-$(setting aws_profile)}"
PROFILE_ID="$(setting dta_profile_id)"
AWS_REGION="$(out region)"; export AWS_REGION
DATASTORE="$(out healthlake_datastore_id)"
KEY="$(out healthlake_kms_key_arn)"
ROLE="$(out dta_role_arn)"
SOURCE="s3://$(bucket source)/initial-load/"
OUTPUT="s3://$(bucket output)/import/"

for t in $TABLES; do
  aws s3 cp --only-show-errors "$DATA_DIR/$t.csv" "$SOURCE"
done
JOB="$(aws healthlake start-fhir-import-job --datastore-id "$DATASTORE" --profile-id "$PROFILE_ID" --input-format CSV \
  --input-data-config "{\"S3Uri\":\"$SOURCE\"}" \
  --job-output-data-config "{\"S3Configuration\":{\"S3Uri\":\"$OUTPUT\",\"KmsKeyId\":\"$KEY\"}}" \
  --data-access-role-arn "$ROLE" --job-name initial-load --client-token "initial-load-$(date +%s)" \
  --query JobId --output text)"
echo "Import job $JOB started. It takes a few minutes."

while :; do
  STATUS="$(aws healthlake describe-fhir-import-job --datastore-id "$DATASTORE" --job-id "$JOB" \
    --query ImportJobProperties.JobStatus --output text)"
  case "$STATUS" in
    COMPLETED) break ;;
    SUBMITTED|QUEUED|IN_PROGRESS) sleep 15 ;;
    *) echo "The import ended as $STATUS. Rejected resources are listed under $OUTPUT" >&2; exit 1 ;;
  esac
done
aws healthlake describe-fhir-import-job --datastore-id "$DATASTORE" --job-id "$JOB" \
  --query ImportJobProperties.JobProgressReport --output json
