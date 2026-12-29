"""Lambda: convert database changes to FHIR with DTA and write them to HealthLake.

It reads the shared Kinesis stream in batches. See docs/cdc_to_healthlake.md for the design.

Never log row contents.
"""
import base64
import csv
import hashlib
import io
import json
import os
import random
import time
import urllib.error
import urllib.request
from collections import defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

import boto3
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest
from botocore.exceptions import ClientError

REGION = os.environ["AWS_REGION"]
DEAD_LETTER_URL = os.environ["DEAD_LETTER_URL"]
FHIR_ENDPOINT = os.environ["FHIR_ENDPOINT"].rstrip("/") + "/"
POSITIONS_TABLE = os.environ["POSITIONS_TABLE"]
PROFILE_ID = os.environ["DTA_PROFILE_ID"]
TRANSFORM_URL = f"https://datatransformation.healthlake.{REGION}.amazonaws.com/transform-data"

# What dta/profile/mapping-config.yaml makes from each row: resource type -> column with its id.
# "owned" is deleted with the row. The other resources are shared with other rows, so they stay.
TABLES = {
    "member": {"key": "member_id", "owned": "Patient", "resources": {"Patient": "member_id"}},
    "coverage": {
        "key": "coverage_id", "owned": "Coverage",
        "resources": {"Coverage": "coverage_id", "Organization": "payer_id"},
    },
    "prior_authorization": {
        "key": "authorization_id", "owned": None,
        "resources": {"Practitioner": "requesting_provider_id", "Organization": "servicing_facility_id"},
    },
    "eligibility_request": {
        "key": "eligibility_request_id", "owned": "CoverageEligibilityRequest",
        "resources": {"CoverageEligibilityRequest": "eligibility_request_id"},
    },
}
COLUMNS = {
    table: [c for c in json.loads((Path(__file__).parent / f"schemas/{table}.json").read_text())["properties"]
            if not c.startswith("cdc_")]
    for table in TABLES
}

# Rows that src/write_back.py created from a Claim. Converting them would replace the provider and
# facility resources the Claim refers to with the few fields the row has.
WRITTEN_BACK = "HEALTHLAKE"

MAX_CSV_BYTES = 400_000     # TransformData takes 500 KB per call
MAX_BUNDLE_ENTRIES = 200    # HealthLake takes 500
ATTEMPTS = 5

session = boto3.Session()
dynamodb = session.client("dynamodb")
sqs = session.client("sqs")


class Retry(Exception):
    """A temporary failure. Lambda retries the batch in order, so no change is lost or overtaken."""


class Rejected(Exception):
    """The request itself is bad, so sending it again can't work."""


# --- HTTP: no AWS SDK covers TransformData or the FHIR API ---

def post(url, body, content_type):
    data = json.dumps(body).encode()
    for attempt in range(ATTEMPTS):
        request = AWSRequest("POST", url, data=data, headers={"Content-Type": content_type})
        SigV4Auth(session.get_credentials().get_frozen_credentials(), "healthlake", REGION).add_auth(request)
        try:
            with urllib.request.urlopen(
                urllib.request.Request(url, data=data, method="POST", headers=dict(request.headers.items())),
                timeout=30,
            ) as response:
                return json.loads(response.read())
        except urllib.error.HTTPError as error:
            problem = f"HTTP {error.code}"
            if error.code in (400, 413, 422):
                raise Rejected(problem) from None
            if error.code != 429 and error.code < 500:
                break
        except (urllib.error.URLError, OSError) as error:
            problem = type(error).__name__
        if attempt < ATTEMPTS - 1:
            backoff(attempt)
    raise Retry(f"{problem} from {url.split('/')[2]}")


def backoff(attempt):
    time.sleep(random.uniform(0.5, 1) * 2**attempt)


def dead_letter(reason, payload):
    sqs.send_message(QueueUrl=DEAD_LETTER_URL, MessageBody=json.dumps(
        {"source": "load-healthlake", "error": reason, "payload": payload}))


# --- 1. Read the batch ---

def parse(payload):
    """A change, or None if it is not a row of a table we convert."""
    record = json.loads(payload)
    metadata = record["metadata"]
    table = metadata.get("table-name")
    if metadata.get("record-type") != "data" or table not in TABLES:
        return None
    change = {
        "table": table,
        "row": record["data"],
        "key": record["data"][TABLES[table]["key"]],
        "delete": metadata["operation"] == "delete",
        "position": metadata["stream-position"],
        "committed": metadata["commit-timestamp"],
    }
    if not change["key"] or not change["position"]:
        raise ValueError("no key or position")
    # A write replaces the whole resource, so a partial row would erase data.
    if not change["delete"] and (missing := [c for c in COLUMNS[table] if c not in change["row"]]):
        raise ValueError(f"missing columns {missing}")
    return change


def latest_changes(records, counts):
    """Only the newest change of each row matters, because each write is a complete row."""
    latest = {}
    for record in records:
        payload = base64.b64decode(record["kinesis"]["data"])
        try:
            change = parse(payload)
        except (ValueError, KeyError, TypeError, AttributeError) as error:
            dead_letter(f"unreadable: {type(error).__name__}", payload.decode(errors="replace"))
            counts["dead_letter"] += 1
            continue
        if change is None:
            counts["not_mapped"] += 1
            continue
        if change["row"].get("source_system") == WRITTEN_BACK:
            counts["written_back"] += 1
            continue
        row = (change["table"], change["key"])
        if row not in latest or change["position"] > latest[row]["position"]:
            latest[row] = change
    return sorted(latest.values(), key=lambda c: c["position"])


# --- 2. Version guard: the position of the last change written to each resource ---

def targets(change):
    """The resources a change writes or deletes, such as Patient/123."""
    table = TABLES[change["table"]]
    if change["delete"]:
        return [f"{table['owned']}/{change['key']}"] if table["owned"] else []
    return [f"{kind}/{change['row'][column]}" for kind, column in table["resources"].items()
            if change["row"][column]]


def read_positions(names):
    stored, names = {}, sorted(names)
    for start in range(0, len(names), 100):
        request = {POSITIONS_TABLE: {
            "Keys": [{"resource": {"S": n}} for n in names[start:start + 100]], "ConsistentRead": True}}
        for attempt in range(ATTEMPTS):
            result = dynamodb.batch_get_item(RequestItems=request)
            for item in result["Responses"].get(POSITIONS_TABLE, []):
                stored[item["resource"]["S"]] = {k: v["S"] for k, v in item.items()}
            request = result.get("UnprocessedKeys")
            if not request:
                break
            backoff(attempt)
        else:
            raise Retry("positions not read")
    return stored


def save_position(write):
    try:
        dynamodb.put_item(
            TableName=POSITIONS_TABLE,
            Item={"resource": {"S": write["name"]}, "position": {"S": write["position"]},
                  "content": {"S": write["content"]}},
            ConditionExpression="attribute_not_exists(#p) OR #p < :p",
            ExpressionAttributeNames={"#p": "position"},
            ExpressionAttributeValues={":p": {"S": write["position"]}},
        )
    except ClientError as error:
        if error.response["Error"]["Code"] != "ConditionalCheckFailedException":
            raise


def save_positions(writes):
    with ThreadPoolExecutor(10) as pool:
        list(pool.map(save_position, writes))


# --- 3. Convert with DTA ---

def to_csv(table, changes):
    out = io.StringIO()
    writer = csv.writer(out)
    writer.writerow(COLUMNS[table])
    for change in changes:
        writer.writerow(["" if change["row"][c] is None else change["row"][c] for c in COLUMNS[table]])
    return out.getvalue()


def chunks(changes):
    """Groups of changes that fit in one TransformData call."""
    group, size = [], 0
    for change in changes:
        length = len(json.dumps(change["row"]).encode())
        if group and size + length > MAX_CSV_BYTES:
            yield group
            group, size = [], 0
        group.append(change)
        size += length
    if group:
        yield group


def transform(changes):
    """FHIR resources by name. A name has one resource for each row that produced it, oldest first."""
    tables = defaultdict(list)
    for change in changes:
        tables[change["table"]].append(change)
    result = post(TRANSFORM_URL, {
        "ProfileId": PROFILE_ID,
        "InputData": {"CsvInput": {t: to_csv(t, rows) for t, rows in tables.items()}},
        "DriftDetectionEnabled": True,
        "ProvenanceEnabled": False,    # otherwise every call adds two resources
    }, "application/json")
    resources = defaultdict(list)
    for entry in json.loads(result["TransformedData"]).get("entry", []):
        resource = entry["resource"]
        resources[f"{resource['resourceType']}/{resource.get('id')}"].append(resource)
    return resources


def convert(changes, stored, counts):
    """Writes for the rows that changed. DTA can answer 200 without a row, so every row is checked."""
    writes = {}
    groups = deque(chunks(changes))
    while groups:
        group = groups.popleft()
        try:
            resources = transform(group)
        except Rejected as error:
            # Halve the group until the bad row is alone, so that it can't block the shard.
            if len(group) > 1:
                middle = len(group) // 2
                groups.extendleft([group[middle:], group[:middle]])
            else:
                dead_letter(f"rejected by DTA: {error}", group[0])
                counts["dead_letter"] += 1
            time.sleep(1)
            continue
        if groups:
            time.sleep(1)    # TransformData allows 1 call per second
        rows_of = defaultdict(list)
        for change in group:
            for name in targets(change):
                rows_of[name].append(change)
        dropped = {}
        for name, rows in rows_of.items():
            if len(resources[name]) < len(rows):
                dropped.update({(c["table"], c["key"]): c for c in rows})
                continue
            position = rows[-1]["position"]
            if position <= stored.get(name, {}).get("position", ""):
                continue
            resource = resources[name][-1]
            writes[name] = {
                "name": name, "position": position, "committed": rows[-1]["committed"],
                "content": hashlib.sha256(json.dumps(resource, sort_keys=True).encode()).hexdigest(),
                "entry": {"resource": resource, "request": {"method": "PUT", "url": name}},
            }
        for change in dropped.values():
            dead_letter("not converted by DTA", change)
            counts["dead_letter"] += 1
    return writes


# --- 4. Write to HealthLake ---

def write(writes, counts):
    """Send a batch Bundle and check the status of each entry."""
    for attempt in range(ATTEMPTS):
        try:
            response = post(FHIR_ENDPOINT, {
                "resourceType": "Bundle", "type": "batch", "entry": [w["entry"] for w in writes],
            }, "application/fhir+json")
        except Rejected as error:
            if len(writes) > 1:
                middle = len(writes) // 2
                write(writes[:middle], counts)
                write(writes[middle:], counts)
            else:
                dead_letter(f"rejected by HealthLake: {error}",
                            {"entry": writes[0]["entry"], "position": writes[0]["position"]})
                counts["dead_letter"] += 1
            return
        if len(response.get("entry", [])) != len(writes):
            raise Retry("HealthLake did not answer every entry")
        done, again = [], []
        for item, entry in zip(writes, response["entry"]):
            status = int(str(entry["response"]["status"])[:3])
            deleting = item["entry"]["request"]["method"] == "DELETE"
            if status < 300 or (deleting and status in (404, 410)):
                done.append(item)
                counts["deleted" if deleting else "written"] += 1
            elif status in (409, 429) or status >= 500:
                again.append(item)
            else:
                dead_letter(f"rejected by HealthLake: {status}",
                            {"entry": item["entry"], "position": item["position"],
                             "outcome": entry["response"].get("outcome")})
                counts["dead_letter"] += 1
        save_positions(done)
        if not again:
            return
        writes = again
        if attempt < ATTEMPTS - 1:
            backoff(attempt)
    raise Retry(f"{len(writes)} entries still failing")


def handler(event, context):
    counts = defaultdict(int, received=len(event["Records"]))
    latest = latest_changes(event["Records"], counts)
    # Deleting a prior authorization deletes nothing: its provider and facility are shared.
    changes = [c for c in latest if targets(c)]
    counts["nothing_to_do"] = len(latest) - len(changes)

    stored = read_positions({name for change in changes for name in targets(change)})
    fresh = [c for c in changes
             if any(c["position"] > stored.get(n, {}).get("position", "") for n in targets(c))]
    counts["already_applied"] = len(changes) - len(fresh)

    writes = convert([c for c in fresh if not c["delete"]], stored, counts)
    for change in fresh:
        if change["delete"]:
            name = targets(change)[0]
            writes[name] = {"name": name, "position": change["position"], "committed": change["committed"],
                            "content": "deleted", "entry": {"request": {"method": "DELETE", "url": name}}}

    # Many rows repeat the same payer, provider or facility. Don't store a new version of those.
    unchanged = [w for w in writes.values() if w["content"] == stored.get(w["name"], {}).get("content")]
    save_positions(unchanged)
    counts["unchanged"] = len(unchanged)

    skip = {w["name"] for w in unchanged}
    pending = [w for w in writes.values() if w["name"] not in skip]
    for start in range(0, len(pending), MAX_BUNDLE_ENTRIES):
        write(pending[start:start + MAX_BUNDLE_ENTRIES], counts)

    if pending:
        oldest = min(datetime.fromisoformat(w["committed"]) for w in pending)
        counts["max_lag_seconds"] = round((datetime.now(timezone.utc) - oldest).total_seconds(), 1)
    print(json.dumps(counts))
