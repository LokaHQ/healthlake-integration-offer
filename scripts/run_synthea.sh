#!/usr/bin/env bash
# Generate the synthetic population as Synthea CSV.
# Fixed seeds and a fixed end date make every run produce the same patients.
set -euo pipefail
SYNTHEA_VERSION="${SYNTHEA_VERSION:-v4.0.0}"
POPULATION="${POPULATION:-200}"
SEED="${SEED:-2026}"
END_DATE="${END_DATE:-20261208}"   # reference and end date, keep in step with build_mock.py --today
STATE="${STATE:-Massachusetts}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JAR="$ROOT/data/synthea/synthea-with-dependencies-$SYNTHEA_VERSION.jar"
OUT="$ROOT/data/synthea/output"
[[ -f "$JAR" ]] || { echo "Missing $JAR, run scripts/get_synthea.sh first" >&2; exit 1; }
rm -rf "$OUT"
java -jar "$JAR" -s "$SEED" -cs "$SEED" -p "$POPULATION" -r "$END_DATE" -e "$END_DATE" \
  --exporter.baseDirectory="$OUT" \
  --exporter.csv.export=true --exporter.fhir.export=false \
  --exporter.hospital.fhir.export=false --exporter.practitioner.fhir.export=false \
  "$STATE"
echo "Synthea CSV written to $OUT/csv"
