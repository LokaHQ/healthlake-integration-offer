#!/usr/bin/env bash
# Run a command with a connection to the private RDS database, through the bastion.
# Usage: scripts/with_rds.sh scripts/load_postgres.sh
#        scripts/with_rds.sh psql
#        scripts/with_rds.sh            hold the tunnel open for a SQL client, until Ctrl+C
# The command gets PGURL and the PG* variables. The tunnel closes when the command ends.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TF="$ROOT/infra/terraform"
out() { terraform -chdir="$TF" output -raw "$1"; }

export AWS_PROFILE="${AWS_PROFILE:-$(sed -nE 's/^aws_profile *= *"(.*)"/\1/p' "$TF/terraform.tfvars")}"
AWS_REGION="$(out region)"; export AWS_REGION
INSTANCE="$(out bastion_instance_id)"
ENDPOINT="$(out database_endpoint)"   # host:port
PORT="${LOCAL_PORT:-15432}"
SECRET="$(aws secretsmanager get-secret-value --secret-id "$(out database_secret_arn)" --query SecretString --output text)"
field() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1" <<<"$SECRET"; }

command -v session-manager-plugin >/dev/null || { echo "Install the AWS session-manager-plugin first" >&2; exit 1; }
if nc -z 127.0.0.1 "$PORT" 2>/dev/null; then
  echo "Port $PORT is in use. Set LOCAL_PORT to another one" >&2; exit 1
fi

LOG="$(mktemp)"
TUNNEL=""
# The plugin is a child of the aws command, so stop both.
cleanup() {
  if [[ -n "$TUNNEL" ]]; then pkill -P "$TUNNEL" 2>/dev/null || true; kill "$TUNNEL" 2>/dev/null || true; wait "$TUNNEL" 2>/dev/null || true; fi
  rm -f "$LOG"
}
trap cleanup EXIT

aws ssm start-session --target "$INSTANCE" --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "host=${ENDPOINT%:*},portNumber=${ENDPOINT##*:},localPortNumber=$PORT" >"$LOG" 2>&1 &
TUNNEL=$!

PGUSER="$(field username)"; PGPASSWORD="$(field password)"; PGDATABASE="$(out database_name)"
export PGUSER PGPASSWORD PGDATABASE PGHOST=127.0.0.1 PGPORT="$PORT" PGSSLMODE=require
export PGURL="postgresql://$PGUSER@$PGHOST:$PGPORT/$PGDATABASE?sslmode=require"   # password: PGPASSWORD

for _ in $(seq 30); do
  kill -0 "$TUNNEL" 2>/dev/null || { cat "$LOG" >&2; echo "The tunnel to the bastion failed" >&2; exit 1; }
  nc -z "$PGHOST" "$PGPORT" 2>/dev/null && break
  sleep 1
done
if [[ $# -gt 0 ]]; then
  "$@"
else
  echo "Tunnel open. Host $PGHOST, port $PGPORT, user $PGUSER, database $PGDATABASE, SSL on. Ctrl+C to close."
  wait "$TUNNEL"
fi
