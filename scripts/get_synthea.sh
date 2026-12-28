#!/usr/bin/env bash
# Download the pinned Synthea release jar into data/synthea/.
set -euo pipefail
SYNTHEA_VERSION="${SYNTHEA_VERSION:-v4.0.0}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/data/synthea"
JAR="$DEST/synthea-with-dependencies-$SYNTHEA_VERSION.jar"
mkdir -p "$DEST"
if [[ -f "$JAR" ]]; then
  echo "Already downloaded: $JAR"
  exit 0
fi
curl -fL --retry 3 -o "$JAR.part" \
  "https://github.com/synthetichealth/synthea/releases/download/$SYNTHEA_VERSION/synthea-with-dependencies.jar"
mv "$JAR.part" "$JAR"
echo "Downloaded $JAR"
