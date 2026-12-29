"""Write the JSON Schema of each streaming table from sql/01_schema.sql.

Usage: uv run src/build_stream_schemas.py            write infra/terraform/schemas/<table>.json
       uv run src/build_stream_schemas.py --check    exit 1 if a file is out of date

Kinesis creates each streaming table from its schema and can't change it later, so a new column
means replacing that table's channel. See docs/infrastructure.md.
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "infra/terraform/schemas"

# Ids stay plain strings: not every query engine reads the Iceberg uuid type.
TYPES = {
    "uuid": {"type": "string"},
    "text": {"type": "string"},
    "date": {"type": "string", "format": "date"},
    "timestamptz": {"type": "string", "format": "date-time"},
    "int": {"type": "integer", "maximum": 2147483647},
    "numeric": {"type": "number"},
    "boolean": {"type": "boolean"},
}

# Added by the router. cdc_commit_ts partitions the table by hour.
CDC_COLUMNS = {
    "cdc_operation": {"type": "string"},
    "cdc_commit_ts": {"type": "string", "format": "date-time"},
    "cdc_stream_position": {"type": "string"},
    "cdc_transaction_id": {"type": "string"},
}
CDC_REQUIRED = ["cdc_operation", "cdc_commit_ts", "cdc_stream_position"]


def schemas():
    sql = re.sub(r"--.*", "", (ROOT / "sql/01_schema.sql").read_text())
    for table, body in re.findall(r"CREATE TABLE (\w+) \((.*?)\n\);", sql, re.S):
        body = re.sub(r"\([^)]*\)", "", body)    # numeric(12,2) -> numeric
        columns = [part.split() for part in body.split(",") if part.strip()]
        key = next(c[0] for c in columns if "PRIMARY" in c)
        yield table, {
            "$schema": "http://json-schema.org/draft-07/schema#",
            "title": table,
            "type": "object",
            "properties": {**{c[0]: TYPES[c[1]] for c in columns}, **CDC_COLUMNS},
            # Only what identifies a change: a missing required column rejects the whole record.
            "required": list(dict.fromkeys([key, "member_id", *CDC_REQUIRED])),
        }


def main():
    stale = []
    for table, schema in schemas():
        path, text = OUT / f"{table}.json", json.dumps(schema, indent=2) + "\n"
        if not path.exists() or path.read_text() != text:
            stale.append(path.name)
            if "--check" not in sys.argv:
                path.write_text(text)
    print("Out of date:" if "--check" in sys.argv else "Written:", ", ".join(stale) or "none")
    if stale and "--check" in sys.argv:
        sys.exit(1)


if __name__ == "__main__":
    main()
