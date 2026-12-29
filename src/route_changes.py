"""Lambda: copy each change from the shared stream to the stream of its own table.

A Kinesis stream can feed only one streaming table, so every table needs its own stream. The shared
stream stays the source for HealthLake: it keeps all of a patient's changes in order across tables.

Each change becomes one flat record: the row's columns plus cdc_operation, cdc_commit_ts,
cdc_stream_position and cdc_transaction_id. Retries can send a change twice, so readers remove
duplicates by cdc_stream_position.

Never log row contents.
"""
import base64
import json
import os
import time
from pathlib import Path

import boto3

STREAMS = json.loads(os.environ["TABLE_STREAMS"])    # table name -> stream name
DEAD_LETTER_URL = os.environ["DEAD_LETTER_URL"]
SCHEMAS = {t: json.loads((Path(__file__).parent / f"schemas/{t}.json").read_text()) for t in STREAMS}

kinesis = boto3.client("kinesis")
sqs = boto3.client("sqs")


def flatten(change):
    """(table, flat row), or None for records that are not row changes of a routed table."""
    metadata = change["metadata"]
    if metadata.get("record-type") != "data" or metadata.get("table-name") not in STREAMS:
        return None
    table = metadata["table-name"]
    schema = SCHEMAS[table]
    row = {
        **change["data"],
        "cdc_operation": metadata["operation"],
        "cdc_commit_ts": metadata["commit-timestamp"],
        "cdc_stream_position": metadata["stream-position"],
        "cdc_transaction_id": str(metadata["transaction-id"]),
    }
    # Leave out empty columns: the table shows a missing optional column as null.
    row = {c: v for c, v in row.items() if c in schema["properties"] and v is not None}
    for column, value in row.items():
        # DMS sends PostgreSQL booleans as text.
        if schema["properties"][column]["type"] == "boolean" and isinstance(value, str):
            row[column] = {"true": True, "false": False}[value]
    missing = [c for c in schema["required"] if c not in row]
    if missing:
        raise ValueError(f"missing {missing}")
    return table, row


def put(stream, entries):
    """Send all entries, retrying the ones Kinesis rejects. Raises if some still fail."""
    for attempt in range(5):
        result = kinesis.put_records(StreamName=stream, Records=entries)
        if not result["FailedRecordCount"]:
            return
        entries = [e for e, r in zip(entries, result["Records"]) if "ErrorCode" in r]
        time.sleep(0.2 * 2**attempt)
    raise RuntimeError(f"{len(entries)} records not accepted by {stream}")


def handler(event, context):
    batches, dead = {}, 0
    for record in event["Records"]:
        payload = base64.b64decode(record["kinesis"]["data"])
        try:
            routed = flatten(json.loads(payload))
        except (ValueError, KeyError, TypeError, AttributeError) as error:
            # It can never succeed, and retrying it would block the shard.
            sqs.send_message(
                QueueUrl=DEAD_LETTER_URL,
                MessageBody=json.dumps({
                    "source": "route-changes",
                    "error": type(error).__name__,
                    "sequence_number": record["kinesis"]["sequenceNumber"],
                    "payload": payload.decode(errors="replace"),
                }),
            )
            dead += 1
            continue
        if routed:
            table, row = routed
            batches.setdefault(table, []).append(
                {"Data": json.dumps(row).encode(), "PartitionKey": row["member_id"]})

    # An error here makes Lambda retry the whole batch, so nothing is lost.
    for table, entries in batches.items():
        put(STREAMS[table], entries)
    print(json.dumps({"received": len(event["Records"]), "dead_letter": dead,
                      "routed": {t: len(e) for t, e in batches.items()}}))
