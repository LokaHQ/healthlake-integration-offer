"""Write prior authorization requests from HealthLake back to the source database.

HealthLake notifies that a Claim was written -> EventBridge -> SQS -> this code -> PostgreSQL.
See docs/healthlake_to_postgres.md for the design.

It runs as a Lambda function on the queue, or on your machine through the tunnel:
  scripts/run_write_back.sh             until Ctrl+C
  scripts/run_write_back.sh --once      until the queue is empty

Never log row or Claim contents.
"""
import json
import os
import re
import sys
import urllib.error
import urllib.request
import uuid
from collections import defaultdict
from datetime import datetime, timedelta, timezone

import boto3
import psycopg
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest

# Marks the rows written here. load_healthlake.py skips them, so they don't go back to HealthLake.
SOURCE_SYSTEM = "HEALTHLAKE"
DB_USER = "write_back"

CODE_SYSTEMS = {
    "http://www.ama-assn.org/go/cpt": "CPT",
    "https://www.cms.gov/Medicare/Coding/HCPCSReleaseCodeSets": "HCPCS",
    "http://www.cms.gov/Medicare/Coding/HCPCSReleaseCodeSets": "HCPCS",
}
X12_SERVICE_TYPE = "https://x12.org/codes/service-type-codes"
ICD10 = "http://hl7.org/fhir/sid/icd-10-cm"
SNOMED = "http://snomed.info/sct"
PRIORITIES = {"normal": "STANDARD", "deferred": "STANDARD", "stat": "EXPEDITED"}
STATUSES = {"active": "OPEN", "cancelled": "CLOSED", "entered-in-error": "CLOSED"}
UNITS = {"DAYS", "VISITS", "UNITS"}

# X12 service type -> service category and request type, as in the source data.
SERVICE_TYPES = {
    "PT": ("PHYSICAL_THERAPY", "OUTPATIENT"), "42": ("HOME_HEALTH", "POST_ACUTE"),
    "48": ("INPATIENT", "INPATIENT"), "12": ("DME", "DME"), "18": ("DME", "DME"),
    "76": ("DIALYSIS", "OUTPATIENT"), "AG": ("SKILLED_NURSING", "POST_ACUTE"),
    "78": ("CHEMOTHERAPY", "OUTPATIENT"), "BF": ("PULMONARY_REHAB", "OUTPATIENT"),
    "45": ("HOSPICE", "POST_ACUTE"), "AI": ("SUBSTANCE_USE_INPATIENT", "INPATIENT"),
    "6": ("RADIATION_THERAPY", "OUTPATIENT"),
}
OTHER_SERVICE = ("OTHER", "OUTPATIENT")

# A later version of the Claim replaces these. The others keep their first value.
UPDATED = [
    "coverage_id", "payer_id", "request_type", "priority", "requesting_provider_id",
    "requesting_provider_npi", "requesting_provider_name", "servicing_facility_id",
    "servicing_facility_npi", "servicing_facility_name", "service_category", "x12_service_type",
    "service_code_system", "service_code", "service_display", "unit_type", "requested_units",
    "submitted_amount", "service_from_date", "service_to_date", "primary_dx_code", "primary_dx_desc",
    "primary_dx_icd10", "updated_ts",
]

session = boto3.Session()


class Rejected(Exception):
    """The Claim can't become a row. The message must not contain patient data."""


# --- 1. Read the notification and the current Claim ---

def claim_ids(event):
    """Ids of the Claims in a notification. The handshake sent on activation has none."""
    ids = set()
    for entry in event["detail"]["notificationBundlePayload"].get("entry", []):
        for item in entry["resource"].get("notificationEvent", []):
            kind, _, resource_id = item["focus"].partition("/")
            if kind == "Claim":
                ids.add(resource_id)
    return sorted(ids)


def fhir(method, path, body=None):
    """Call the FHIR API. No AWS SDK covers it."""
    url = os.environ["FHIR_ENDPOINT"].rstrip("/") + "/" + path
    data = json.dumps(body).encode() if body is not None else None
    request = AWSRequest(method, url, data=data, headers={"Content-Type": "application/fhir+json"} if data else {})
    SigV4Auth(session.get_credentials().get_frozen_credentials(), "healthlake",
              os.environ["AWS_REGION"]).add_auth(request)
    with urllib.request.urlopen(
        urllib.request.Request(url, data=data, method=method, headers=dict(request.headers.items())), timeout=20,
    ) as response:
        text = response.read()
    return json.loads(text) if text else {}


def read_claim(claim_id):
    """The current version, so a late or repeated notification can't bring back old data."""
    try:
        return fhir("GET", f"Claim/{claim_id}")
    except urllib.error.HTTPError as error:
        if error.code in (404, 410):
            return None
        raise


# --- 2. Turn the Claim into a row ---

def reference(value, kind):
    """The UUID in a reference such as Patient/<id>, or None."""
    match = re.fullmatch(rf"(?:.*/)?{kind}/([^/]+)", (value or {}).get("reference", ""))
    try:
        return str(uuid.UUID(match[1])) if match else None
    except ValueError:
        return None


def coding(concept, *systems):
    return next((c for c in (concept or {}).get("coding", []) if c.get("system") in systems), {})


def need(value, what):
    if value is None or value == "":
        raise Rejected(f"missing or unsupported {what}")
    return value


def authorization_id(claim_id):
    """The Claim id, so the row and the Claim can always be matched. Other id formats get a stable UUID."""
    try:
        return str(uuid.UUID(claim_id))
    except ValueError:
        return str(uuid.uuid5(uuid.NAMESPACE_URL, f"Claim/{claim_id}"))


def to_row(claim):
    """The prior_authorization row, without what the database knows: payer and tenant."""
    if claim.get("use") != "preauthorization":
        raise Rejected("Claim.use is not preauthorization")
    items = claim.get("item", [])
    if len(items) != 1:
        raise Rejected(f"{len(items)} items, and the table holds one")
    item = items[0]

    procedure = need(coding(item.get("productOrService"), *CODE_SYSTEMS), "procedure code")
    service_type = need(coding(item.get("category"), X12_SERVICE_TYPE).get("code"), "service type")
    category, request_type = SERVICE_TYPES.get(service_type, OTHER_SERVICE)
    quantity = item.get("quantity", {})
    unit = (quantity.get("unit") or "UNITS").upper()
    units = need(quantity.get("value"), "quantity")
    if unit not in UNITS or units != int(units) or units < 1:
        raise Rejected("unsupported quantity")
    period = item.get("servicedPeriod") or {"start": item.get("servicedDate"), "end": item.get("servicedDate")}
    start = need(period.get("start"), "service date")[:10]
    priority = (claim.get("priority", {}).get("coding") or [{}])[0].get("code")

    insurance = next((i for i in claim.get("insurance", []) if i.get("focal")), {})
    concepts = [d.get("diagnosisCodeableConcept") for d in
                sorted(claim.get("diagnosis", []), key=lambda d: d.get("sequence", 0))][:1]
    diagnosis = concepts[0] if concepts else None
    provider, facility = claim.get("provider", {}), claim.get("facility", {})
    amount = item.get("net") or claim.get("total") or {}

    row_id = authorization_id(claim["id"])
    changed = datetime.fromisoformat(claim["meta"]["lastUpdated"]).astimezone(timezone.utc)
    priority = need(PRIORITIES.get(priority), "priority")
    return {
        "authorization_id": row_id,
        "auth_number": "HL" + uuid.UUID(row_id).hex[:16].upper(),
        "member_id": need(reference(claim.get("patient"), "Patient"), "patient"),
        "coverage_id": need(reference(insurance.get("coverage"), "Coverage"), "focal coverage"),
        "request_type": request_type,
        "review_type": "PROSPECTIVE",
        "priority": priority,
        "requesting_provider_id": reference(provider, "Practitioner"),
        "requesting_provider_npi": provider.get("identifier", {}).get("value"),
        "requesting_provider_name": provider.get("display"),
        # Claim.facility is a Location in FHIR. Its id is the facility's Organization id.
        "servicing_facility_id": reference(facility, "Location"),
        "servicing_facility_npi": facility.get("identifier", {}).get("value"),
        "servicing_facility_name": facility.get("display"),
        "service_category": category,
        "x12_service_type": service_type,
        "service_code_system": CODE_SYSTEMS[procedure["system"]],
        "service_code": need(procedure.get("code"), "procedure code"),
        "service_display": procedure.get("display"),
        "unit_type": unit,
        "requested_units": int(units),
        "submitted_amount": amount.get("value"),
        "service_from_date": start,
        "service_to_date": (period.get("end") or start)[:10],
        "primary_dx_code": coding(diagnosis, SNOMED).get("code"),
        "primary_dx_desc": coding(diagnosis, SNOMED).get("display"),
        "primary_dx_icd10": coding(diagnosis, ICD10).get("code"),
        "received_ts": changed,
        "due_ts": changed + (timedelta(hours=72) if priority == "EXPEDITED" else timedelta(days=7)),
        "request_status": STATUSES[claim["status"]],
        "tracer_id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"tracer/Claim/{claim['id']}")),
        "source_system": SOURCE_SYSTEM,
        "created_ts": changed,
        "updated_ts": changed,
    }


# --- 3. Write the row ---

def connect():
    """Sign in with a short-lived IAM token, so there is no password to store."""
    host, port = os.environ["DB_HOST"], int(os.environ.get("DB_PORT", "5432"))
    token = session.client("rds", region_name=os.environ["AWS_REGION"]).generate_db_auth_token(host, port, DB_USER)
    # Through the tunnel the address differs, but the token is still for the real host.
    return psycopg.connect(
        host=os.environ.get("DB_TUNNEL_HOST", host), port=int(os.environ.get("DB_TUNNEL_PORT", port)),
        dbname=os.environ["DB_NAME"], user=DB_USER, password=token, sslmode="require",
        connect_timeout=10, autocommit=True, options="-c statement_timeout=15000",
    )


def save(connection, row):
    """Insert the row, or update it if this Claim version is newer. Returns what happened."""
    found = connection.execute(
        "SELECT payer_id, tenant_id FROM prior_auth.coverage WHERE coverage_id = %s AND member_id = %s",
        (row["coverage_id"], row["member_id"])).fetchone()
    if not found:
        raise Rejected("the member has no such coverage")
    row = {**row, "payer_id": found[0], "tenant_id": found[1]}
    names = list(row)
    updates = ", ".join(f"{c} = excluded.{c}" for c in UPDATED)
    # Only rows from here can change: a Claim must never overwrite a request the source created.
    # A closed request stays closed, whoever closed it.
    result = connection.execute(f"""
        INSERT INTO prior_auth.prior_authorization AS current ({", ".join(names)})
        VALUES ({", ".join(["%s"] * len(names))})
        ON CONFLICT (authorization_id) DO UPDATE SET {updates},
          request_status = CASE WHEN excluded.request_status = 'CLOSED' THEN 'CLOSED'
                                ELSE current.request_status END
        WHERE current.source_system = excluded.source_system
          AND current.member_id = excluded.member_id
          AND current.updated_ts < excluded.updated_ts
        RETURNING created_ts = updated_ts""", list(row.values())).fetchone()
    if result:
        return "inserted" if result[0] else "updated"
    owner = connection.execute(
        "SELECT source_system, member_id::text FROM prior_auth.prior_authorization WHERE authorization_id = %s",
        (row["authorization_id"],)).fetchone()
    if owner != (SOURCE_SYSTEM, row["member_id"]):
        raise Rejected("the id belongs to another request")
    return "already_applied"


def process(event, connection, counts):
    ids = claim_ids(event)
    if not ids:
        counts["no_claim"] += 1
    for claim_id in ids:
        claim = read_claim(claim_id)
        if claim is None:
            counts["claim_deleted"] += 1
        elif claim.get("status") not in STATUSES:
            counts["draft"] += 1
        else:
            counts[save(connection, to_row(claim))] += 1


def handler(event, context):
    """Messages that fail go back to the queue. After 5 attempts SQS moves them to the dead-letter queue."""
    counts, failures = defaultdict(int, received=len(event["Records"])), []
    with connect() as connection:
        for record in event["Records"]:
            try:
                process(json.loads(record["body"]), connection, counts)
            except Exception as error:   # one bad message must not fail the others
                # Database errors can quote the row, so log only their type.
                reason = str(error) if isinstance(error, Rejected) else type(error).__name__
                print(json.dumps({"message_id": record["messageId"], "error": reason}))
                counts["failed"] += 1
                failures.append({"itemIdentifier": record["messageId"]})
    print(json.dumps(counts))
    return {"batchItemFailures": failures}


# --- Run it without Lambda ---

def poll(once):
    """What Lambda does with the queue: pass batches to the handler, and delete what worked."""
    sqs, queue = session.client("sqs", region_name=os.environ["AWS_REGION"]), os.environ["QUEUE_URL"]
    print("Waiting for notifications. Ctrl+C to stop.", flush=True)
    while True:
        messages = sqs.receive_message(QueueUrl=queue, MaxNumberOfMessages=10, WaitTimeSeconds=10).get("Messages", [])
        if messages:
            result = handler({"Records": [{"messageId": m["MessageId"], "body": m["Body"]} for m in messages]}, None)
            failed = {f["itemIdentifier"] for f in result["batchItemFailures"]}
            for message in messages:
                if message["MessageId"] not in failed:
                    sqs.delete_message(QueueUrl=queue, ReceiptHandle=message["ReceiptHandle"])
        elif once:
            return
        sys.stdout.flush()


if __name__ == "__main__":
    try:
        poll("--once" in sys.argv[1:])
    except KeyboardInterrupt:
        pass
