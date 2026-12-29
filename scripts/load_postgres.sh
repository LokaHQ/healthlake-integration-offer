#!/usr/bin/env bash
# Load the mock tables into PostgreSQL and prepare them for CDC.
# Drops and recreates the prior_auth schema, so any changes made to it are lost.
# Usage: PGURL="postgresql://user:pass@host:5432/db" scripts/load_postgres.sh [mock_dir]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DATA_DIR="${1:-$ROOT/data/mock}"
: "${PGURL:?Set PGURL to the target database}"
TABLES="member coverage prior_authorization decision eligibility_request eligibility_response"   # foreign key order
for t in $TABLES; do
  [[ -f "$DATA_DIR/$t.csv" ]] || { echo "Missing $DATA_DIR/$t.csv, run src/build_mock.py first" >&2; exit 1; }
done
export PGOPTIONS="-c client_min_messages=warning"
run() { psql "$PGURL" -X -v ON_ERROR_STOP=1 -q "$@"; }
run -f "$ROOT/sql/01_schema.sql"
for t in $TABLES; do
  run -c "\copy prior_auth.$t FROM '$DATA_DIR/$t.csv' WITH (FORMAT csv, HEADER true, NULL '')"
  printf '%-22s %s\n' "$t" "$(run -tAc "SELECT count(*) FROM prior_auth.$t")"
done
run -f "$ROOT/sql/02_cdc.sql"
run -f "$ROOT/sql/05_write_back.sql"
echo "Tables are ready for CDC"
