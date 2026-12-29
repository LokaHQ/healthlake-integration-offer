"""Subscribe the event bus to prior authorization requests in HealthLake.

  scripts/claim_subscription.sh create     create the topic and the Subscription, then wait
  scripts/claim_subscription.sh status
  scripts/claim_subscription.sh delete
  scripts/claim_subscription.sh test-claim active|cancelled|delete     write or delete a synthetic Claim

These are FHIR resources in the data store, so Terraform can't manage them.
"""
import json
import os
import sys
import time
import urllib.error
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote

from write_back import fhir

TOPIC_URL = "https://fhir.loka.com/healthlake-cdc/SubscriptionTopic/claim-written"
BACKPORT = "http://hl7.org/fhir/uv/subscriptions-backport/StructureDefinition"
FILTER = "Claim?use=preauthorization"
DAYS = 90


def search(query):
    return [e["resource"] for e in fhir("GET", query).get("entry", [])]


def topics():
    return [t for t in search("SubscriptionTopic") if t.get("url") == TOPIC_URL]


def subscriptions():
    bus = os.environ["EVENT_BUS_ARN"]
    return [s for s in search("Subscription") if s["channel"].get("endpoint") == bus]


def show(items):
    for item in items:
        print(f"{item['resourceType']}/{item['id']}: {item['status']}"
              + (f", ends {item['end'][:10]}" if item.get("end") else "")
              + (f", error: {item['error']}" if item.get("error") else ""))


def create():
    if existing := subscriptions():
        show(existing)
        sys.exit("A Subscription already exists. Delete it first.")
    topic = (topics() or [None])[0] or fhir("POST", "SubscriptionTopic", {
        "resourceType": "SubscriptionTopic", "url": TOPIC_URL, "version": "1.0.0-fhir.r4b",
        "title": "claim-written", "status": "unknown", "description": "A Claim was created or updated",
        "resourceTrigger": [{"description": "Claim created or updated", "resource": "Claim",
                             "supportedInteraction": ["create", "update"]}],
    })
    end = datetime.now(timezone.utc) + timedelta(days=DAYS)
    created = fhir("POST", "Subscription", {
        "resourceType": "Subscription",
        "meta": {"profile": [f"{BACKPORT}/backport-subscription"]},
        "status": "requested", "end": end.isoformat(timespec="seconds"),
        "reason": "Write prior authorization requests back to the source database",
        "criteria": f"{os.environ['FHIR_ENDPOINT'].rstrip('/')}/SubscriptionTopic/{topic['id']}",
        "_criteria": {"extension": [{"url": f"{BACKPORT}/backport-filter-criteria", "valueString": FILTER}]},
        "channel": {
            "type": "event-bridge", "endpoint": os.environ["EVENT_BUS_ARN"], "payload": "application/fhir+json",
            # Only ids leave HealthLake, so no patient data goes through EventBridge and SQS.
            "_payload": {"extension": [{"url": f"{BACKPORT}/backport-payload-content", "valueCode": "id-only"}]},
        },
    })
    print(f"Created Subscription/{created['id']}. Activation usually takes 5 to 10 minutes.", flush=True)
    for _ in range(40):
        current = fhir("GET", f"Subscription/{created['id']}")
        if current["status"] != "requested":
            show([current])
            sys.exit(0 if current["status"] == "active" else "Delete it, fix the cause and create it again.")
        time.sleep(30)
    sys.exit("Still not active after 20 minutes. Check it with the status command.")


def delete():
    for item in subscriptions() + topics():
        name = f"{item['resourceType']}/{quote(item['id'])}"
        fhir("DELETE", name)
        print(f"Deleted {name}")


def test_claim(action):
    claim = json.loads((Path(__file__).parent.parent / "samples/prior_auth_claim.json").read_text())
    name = f"Claim/{claim['id']}"
    if action == "delete":
        fhir("DELETE", name)
        print(f"Deleted {name}")
    else:
        saved = fhir("PUT", name, {**claim, "status": action})
        print(f"Wrote {name} as {action}, version {saved['meta']['versionId']}")


if __name__ == "__main__":
    commands = {"create": create, "delete": delete, "status": lambda: show(topics() + subscriptions())}
    command, *options = sys.argv[1:] or [""]
    if command == "test-claim" and options in (["active"], ["cancelled"], ["delete"]):
        commands[command] = lambda: test_claim(*options)
    elif command not in commands or options:
        sys.exit(__doc__)
    try:
        commands[command]()
    except urllib.error.HTTPError as error:
        sys.exit(f"HealthLake answered {error.code}: {error.read().decode()[:1000]}")
