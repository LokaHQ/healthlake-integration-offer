#!/usr/bin/env bash
# Run the write-back on this machine, through the tunnel, for when its Lambda function can't be deployed.
# Usage: AWS_PROFILE=<profile> scripts/run_write_back.sh [--once]
# Set LOCAL_PORT if another tunnel already uses 15432.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
out() { terraform -chdir="$ROOT/infra/terraform" output -raw "$1"; }

ENDPOINT="$(out database_endpoint)"   # host:port
export DB_HOST="${ENDPOINT%:*}" DB_PORT="${ENDPOINT##*:}"
DB_NAME="$(out database_name)"; export DB_NAME
FHIR_ENDPOINT="$(out fhir_endpoint)"; export FHIR_ENDPOINT
QUEUE_URL="$(out write_back_queue_url)"; export QUEUE_URL
export DB_TUNNEL_HOST=127.0.0.1 DB_TUNNEL_PORT="${LOCAL_PORT:-15432}"

"$ROOT/scripts/with_rds.sh" uv run --project "$ROOT" "$ROOT/src/write_back.py" "$@"
