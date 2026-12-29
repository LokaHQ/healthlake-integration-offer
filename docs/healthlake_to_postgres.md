# From HealthLake back to PostgreSQL

How prior authorization requests that arrive in HealthLake reach the source database, how to turn this on and test it, and what to do when something fails.

**This is not a full two-way sync.** The database stays the system of record. Only one resource type comes back: a FHIR `Claim` with `use = preauthorization` becomes a row in `prior_authorization`.

The code is [src/write_back.py](../src/write_back.py). Its AWS resources are in [write_back.tf](../infra/terraform/write_back.tf).

## The flow

```mermaid
flowchart LR
    HL[(HealthLake)] -->|Subscription:<br/>Claim id only| EB[EventBridge<br/>event bus]
    EB --> Q[SQS queue]
    Q --> FN[Write-back<br/>Lambda or local]
    FN -->|read the current Claim| HL
    FN -->|insert or update| RDS[(RDS PostgreSQL)]
    Q -->|after 5 attempts| DLQ[SQS<br/>dead-letter queue]
```

1. **Notify:** a FHIR Subscription sends a notification each time a matching Claim is created or updated. It has the Claim's id, not its contents, so no patient details go through EventBridge and SQS.
2. **Queue:** SQS holds the notifications while the database is busy or down, and retries them.
3. **Read:** the write-back reads the current Claim from HealthLake.
4. **Check:** it rejects a Claim that the table can't hold, such as one with two items, or with a coverage that isn't the member's.
5. **Write:** it inserts the row, or updates it if this version of the Claim is newer.

## How it stays correct

- **Repeated notifications are safe.** HealthLake can send the same one twice. The Claim id is the row's `authorization_id`, so there is one row per Claim, and a version that was already written changes nothing. For the same reason, no separate table has to match Claims to rows.
- **Late notifications are safe.** The write-back always reads the current Claim, and never replaces a newer version.
- **It can't change the source's own requests.** It only updates rows that it created, marked `source_system = 'HEALTHLAKE'`.
- **Changes don't go around in circles.** The loader never writes Claims, so it can't cause a notification. It also skips rows marked `HEALTHLAKE`. The S3 archive and the streaming tables still get them.
- **Its database access is small.** The user `write_back` can insert and update `prior_authorization`, and read four columns of `coverage`. It signs in with a short-lived IAM token, so it has no password. See [sql/05_write_back.sql](../sql/05_write_back.sql).

## How a Claim becomes a row

| Column | From the Claim |
| --- | --- |
| `authorization_id` | `id`, or a UUID made from it if it isn't one |
| `auth_number` | `HL` and part of the id |
| `member_id`, `coverage_id` | `patient`, and the focal `insurance` |
| `payer_id`, `tenant_id` | The coverage row in the database, not the Claim |
| `requesting_provider_*`, `servicing_facility_*` | `provider` and `facility`: reference, identifier (NPI) and display |
| `service_*`, `x12_service_type`, `request_type` | The item's `category` and `productOrService` |
| `requested_units`, `unit_type`, `submitted_amount` | The item's `quantity` and `net` |
| `primary_dx_*` | The first diagnosis |
| `priority`, `due_ts` | `priority`: `stat` is EXPEDITED and due in 72 hours, others in 7 days |
| `request_status` | `active` is OPEN. `cancelled` and `entered-in-error` are CLOSED. A closed request stays closed |

Draft Claims are ignored. Deleting a Claim doesn't delete the row: HealthLake sends no notification for it here. `review_type` is always PROSPECTIVE.

These rules are our own, for the synthetic tables. A real system needs its own list of required fields and checks.

## Turn it on

Run these from the repository root after [deploying the stack](infrastructure.md#deploy).

1. Create the database user. `scripts/load_postgres.sh` also does this, so skip it if you loaded the data after adding the write-back:

   ```bash
   scripts/with_rds.sh psql -f sql/05_write_back.sql
   ```

2. Create the Subscription. It usually takes 5 to 10 minutes to become active:

   ```bash
   scripts/claim_subscription.sh create
   ```

3. Start the write-back on your machine and leave it running:

   ```bash
   scripts/run_write_back.sh
   ```

The Subscription ends after 90 days. To renew it, delete it and create it again. If you recreate the data store, create the Subscription again too.

### Run it as a Lambda function

The function is off by default. It needs a network interface in the VPC, which Lambda creates with the function's role. An organization policy that requires tags on network interfaces can block that, as it [blocks DMS](infrastructure.md#turn-on-dms). We haven't tried it yet.

1. Run `scripts/build_write_back.sh` to package the code and its PostgreSQL driver.
2. Set `write_back_function = true` in `terraform.tfvars`.
3. Plan and apply. This adds a VPC endpoint for HealthLake, at about $0.01 an hour.

Then stop `scripts/run_write_back.sh`, because both read the same queue.

## Test it

1. Write the synthetic Claim in [samples/prior_auth_claim.json](../samples/prior_auth_claim.json):

   ```bash
   scripts/claim_subscription.sh test-claim active
   ```

2. Watch the write-back's output for `"inserted": 1`, then look at the row:

   ```bash
   scripts/with_rds.sh psql -c "SELECT auth_number, request_status, requested_units, source_system
     FROM prior_auth.prior_authorization WHERE source_system = 'HEALTHLAKE'"
   ```

   If a tunnel is already open, put `LOCAL_PORT=15434` in front of the command.

3. Cancel it. Expect `"updated": 1` and the status CLOSED:

   ```bash
   scripts/claim_subscription.sh test-claim cancelled
   ```

4. If the DMS simulator is running, the loader's log shows `"written_back": 1`, and HealthLake gets nothing new.

5. Clean up:

   ```bash
   scripts/claim_subscription.sh test-claim delete
   scripts/with_rds.sh psql -c "DELETE FROM prior_auth.prior_authorization WHERE source_system = 'HEALTHLAKE'"
   ```

On 2026-12-29 this worked in AWS, with the write-back running locally. HealthLake's notification reached the queue 2.6 seconds after the Claim was written, and the row was updated within seconds. A repeated notification changed nothing, a cancelled Claim closed the request, and the loader skipped the row changes. The Lambda function is still to be tested.

## When something fails

| What happened | What the write-back does |
| --- | --- |
| The database or HealthLake is down | The message goes back to the queue and is tried again 6 minutes later |
| The Claim can't become a row | The same. The log has the reason, without patient details |
| A message fails 5 times | SQS moves it to the queue `<prefix>-write-back-dead-letter`, where it stays for 14 days |
| EventBridge can't reach the queue | EventBridge retries for 24 hours, then sends the notification to the same dead-letter queue |

After fixing the cause, use **Start DLQ redrive** in the SQS console to try the messages again.

If no notifications arrive, run `scripts/claim_subscription.sh status`. If it is `active`, check that the EventBridge rule doesn't filter on your account ID: HealthLake's notifications carry a different one. If the Subscription's status is `error`, the output says why. Delete it, fix the cause, and create it again.

`The KMS key policy for your HealthLake datastore is invalid` means that HealthLake didn't find the key statement it expects. It refused one that limited EventBridge to this event bus. Keep the statement `HealthLakeAndEventBridgeUseTheKey` in [dta.tf](../infra/terraform/dta.tf) without conditions.
