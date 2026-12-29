"""Stand-in for DMS: read committed changes from PostgreSQL and send them to Kinesis.

Usage, through the tunnel:
  scripts/with_rds.sh uv run src/simulate_dms.py --stream <name>          until Ctrl+C
  scripts/with_rds.sh uv run src/simulate_dms.py --out changes.jsonl --once
  scripts/with_rds.sh uv run src/simulate_dms.py --drop-slot              when you finish

It uses a logical replication slot with test_decoding, as our DMS source endpoint does. Records follow
the documented DMS JSON format for Kinesis. Real DMS output can still differ in details such as
timestamp precision, so check the consumer against real records before relying on it.

While the slot exists, PostgreSQL keeps every change that has not been read. Drop it when you finish,
or the database's storage can fill up.
"""
import argparse
import json
import re
import signal
import time
from datetime import datetime, timezone

import boto3
import psycopg

SCHEMA = "prior_auth"
PARTITION_COLUMN = "member_id"
SLOT = "simulated_dms"
OPTIONS = "'include-timestamp', '1', 'skip-empty-xacts', '1'"

CHANGE = re.compile(r"table (\w+)\.(\w+): (INSERT|UPDATE|DELETE): (.*)", re.S)
COLUMN = re.compile(r"(\w+)\[([^\]]+)\]:('(?:[^']|'')*'|\S+)")
COMMIT = re.compile(r"COMMIT (\d+) \(at (.+)\)")


def iso(text):
    return datetime.fromisoformat(text).astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def convert(kind, raw):
    if raw == "null":
        return None
    text = raw[1:-1].replace("''", "'") if raw.startswith("'") else raw
    if kind in ("integer", "bigint", "smallint"):
        return int(text)
    if kind.startswith("numeric"):
        return float(text)
    if kind == "timestamp with time zone":
        return iso(text)
    return text     # DMS sends PostgreSQL booleans as the text true or false


def columns(text):
    return {name: (kind, raw) for name, kind, raw in COLUMN.findall(text)}


def parse_row(operation, text):
    """The new row for inserts and updates, the old row for deletes."""
    if operation == "UPDATE" and text.startswith("old-key: "):
        old, new = text[len("old-key: "):].split(" new-tuple: ", 1)
        old, new = columns(old), columns(new)
        # Long values that did not change are only in the old row.
        new = {c: old.get(c, v) if v[1] == "unchanged-toast-datum" else v for c, v in new.items()}
    else:
        new = columns(text)
    return {c: convert(kind, raw) for c, (kind, raw) in new.items()}


def position(lsn):
    high, low = lsn.split("/")
    return f"{int(high, 16):08X}/{int(low, 16):08X}"    # fixed width, so positions compare as text


def to_records(rows):
    """DMS-style records from the rows of pg_logical_slot_peek_changes, in commit order."""
    pending, records = [], []
    for lsn, xid, data in rows:
        if m := CHANGE.match(data):
            pending.append((lsn, *m.groups()))
        elif m := COMMIT.match(data):
            for number, (_, schema, table, operation, text) in enumerate(pending, 1):
                if schema != SCHEMA:
                    continue
                row = parse_row(operation, text)
                key = row[PARTITION_COLUMN]
                records.append((key, {
                    "data": {**row, "partition_patient_id": key},
                    "metadata": {
                        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
                        "record-type": "data",
                        "operation": operation.lower(),
                        "partition-key-type": "attribute-name",
                        "partition-key-value": key,
                        "schema-name": schema,
                        "table-name": table,
                        "transaction-id": int(str(xid)),
                        "transaction-record-id": number,
                        "commit-timestamp": iso(m[2]),
                        "stream-position": f"{position(str(lsn))}.{number:06d}",
                    }}))
            pending = []
    return records


def send(kinesis, stream, records):
    """One record at a time: PutRecords can fail in part, which would break the order."""
    for key, record in records:
        kinesis.put_record(StreamName=stream, PartitionKey=key, Data=json.dumps(record).encode())


def main():
    ap = argparse.ArgumentParser()
    target = ap.add_mutually_exclusive_group(required=True)
    target.add_argument("--stream", help="Kinesis stream to write to")
    target.add_argument("--out", help="write records to this file instead, one per line")
    target.add_argument("--drop-slot", action="store_true", help="remove the replication slot and exit")
    ap.add_argument("--once", action="store_true", help="send what is waiting, then exit")
    ap.add_argument("--interval", type=float, default=1.0, help="seconds between reads")
    a = ap.parse_args()
    signal.signal(signal.SIGTERM, signal.default_int_handler)

    # The connection comes from the PG* variables that scripts/with_rds.sh sets.
    with psycopg.connect(autocommit=True, options="-c timezone=UTC -c datestyle=ISO") as db:
        exists = db.execute("SELECT 1 FROM pg_replication_slots WHERE slot_name = %s", [SLOT]).fetchone()
        if a.drop_slot:
            if exists:
                db.execute("SELECT pg_drop_replication_slot(%s)", [SLOT])
            print("Slot dropped" if exists else "No slot to drop")
            return
        if not exists:
            db.execute("SELECT pg_create_logical_replication_slot(%s, 'test_decoding')", [SLOT])
            print("Slot created: only changes made from now on are captured")

        kinesis = boto3.client("kinesis") if a.stream else None
        print("Reading changes" + ("" if a.once else ", Ctrl+C to stop"), flush=True)
        try:
            while True:
                rows = db.execute(
                    f"SELECT lsn, xid, data FROM pg_logical_slot_peek_changes(%s, NULL, 1000, {OPTIONS})", [SLOT]).fetchall()
                if rows:
                    records = to_records(rows)
                    if a.stream:
                        send(kinesis, a.stream, records)
                    else:
                        with open(a.out, "a") as f:
                            f.writelines(json.dumps(r) + "\n" for _, r in records)
                    # Release the changes only now, so a failure sends them again instead of losing them.
                    db.execute(f"SELECT count(*) FROM pg_logical_slot_get_changes(%s, %s, NULL, {OPTIONS})",
                               [SLOT, str(rows[-1][0])])
                    for _, r in records:    # never print row contents
                        m = r["metadata"]
                        print(f"{m['stream-position']}  {m['operation']:6s} {m['table-name']}", flush=True)
                elif a.once:
                    break
                else:
                    time.sleep(a.interval)
        except KeyboardInterrupt:
            print("\nStopped. The slot is still there: run --drop-slot when you finish testing.")


if __name__ == "__main__":
    main()
