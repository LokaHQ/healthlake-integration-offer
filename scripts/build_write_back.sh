#!/usr/bin/env bash
# Package the write-back Lambda function with its PostgreSQL driver, built for Lambda (Linux, arm64).
# Run it before planning with write_back_function = true, and again after changing src/write_back.py.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/infra/terraform/build/write_back"
rm -rf "$BUILD"
mkdir -p "$BUILD"
VERSION="$(cd "$ROOT" && uv run python -c 'import psycopg; print(psycopg.__version__)')"
uv pip install --quiet --target "$BUILD" --python-version 3.13 --python-platform aarch64-manylinux_2_28 \
  --only-binary :all: --no-compile-bytecode "psycopg[binary]==$VERSION"
cp "$ROOT/src/write_back.py" "$BUILD/"
echo "Built $BUILD"
