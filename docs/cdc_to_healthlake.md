# From Kinesis to HealthLake

How database changes on the Kinesis stream become FHIR resources in HealthLake, how to follow them, and what to do when something fails.

The code is [src/load_healthlake.py](../src/load_healthlake.py), a Lambda function called the loader. Its AWS resources are in [loader.tf](../infra/terraform/loader.tf).

## The flow

```mermaid
flowchart LR
    KDS[Kinesis<br/>shared stream] -->|up to 200 changes| FN[Lambda<br/>loader]
    FN <-->|last position written| DB[(DynamoDB<br/>positions)]
    FN <-->|CSV in, FHIR out| DTA[DTA<br/>TransformData]
    FN -->|PUT and DELETE| HL[(HealthLake)]
    FN -->|bad records, with their data| DLQ[SQS<br/>dead-letter queue]
```

For each batch, the loader:

1. **Reads the changes** and keeps only the newest one for each row. Every change has the complete row, so older ones add nothing.
2. **Skips old changes.** DynamoDB has the position in the database log of the last change written to each resource. Anything at or before it was already applied.
3. **Converts the rows.** It sends them to `TransformData` as CSV, with all tables in one call. The DTA profile decides what FHIR comes out.
4. **Checks the result.** DTA can answer 200 and still leave out a row, so the loader checks that each row produced the resource ids it should.
5. **Writes to HealthLake** with one batch request of `PUT` and `DELETE` entries, and checks the status of each entry.
6. **Saves the new positions** in DynamoDB.

## What each table becomes

| Table | Insert or update writes | Delete removes |
| --- | --- | --- |
| `member` | Patient | Patient |
| `coverage` | Coverage, and Organization for the payer | Coverage |
| `prior_authorization` | Practitioner, and Organization for the facility | Nothing |
| `eligibility_request` | CoverageEligibilityRequest | CoverageEligibilityRequest |
| `decision`, `eligibility_response` | Not loaded yet: they need data from other tables | |

Payers, providers and facilities are shared by many rows, so deleting one row never deletes them.

FHIR ids come from the source keys, so a change replaces the resource that the initial load created. See [how the tables map to FHIR](dta_profile.md).

`TABLES` in the loader repeats which resources each table produces. Change it together with `dta/profile/mapping-config.yaml`, or good rows will go to the dead-letter queue.

## Order and replays

- **All of a patient's changes stay in order.** The partition key is the patient id, so they share a shard, and Lambda handles one batch at a time for each shard.
- **A replay is safe.** Kinesis and Lambda can deliver a change more than once. The saved position stops an old change from overwriting a newer one, or from bringing back a deleted resource.
- **Unchanged resources are not written again.** DynamoDB also has a hash of the last content written, so 100 coverage rows with the same payer don't create 100 versions of it. The first change to use a payer, provider or facility from the initial load still writes one new version.

> **If you recreate the source database, empty the positions table too.** The log positions of a new database can start lower, and the loader would skip its changes as old.

With more than one shard, two batches can update the same payer or provider at the same time, and the older one could be stored. The next change that includes that resource and changes it corrects it.

## When something fails

| Problem | What the loader does |
| --- | --- |
| DTA or HealthLake is unavailable, throttled, or denies access | Tries 5 times, then fails the batch. Lambda retries it, and later changes on that shard wait, so order is kept |
| A record can't be read, or a column is missing | Sends it to the dead-letter queue and continues |
| DTA leaves out a row | Sends the row to the dead-letter queue and continues |
| DTA or HealthLake rejects a whole request | Splits it in half until the bad row is alone, sends that one to the dead-letter queue and writes the rest |
| HealthLake rejects one resource | Sends that resource to the dead-letter queue and writes the rest |

Lambda retries an outage for up to 6 hours. After that it skips the waiting records, and the dead-letter queue gets only their location in the stream, not their data. Recover them from the stream within its 24-hour retention, or from the S3 archive.

## Settings

| Setting | Value | Why |
| --- | --- | --- |
| Batch size and window | 200 records, 1 second | Puts many rows in each `TransformData` call |
| Batches at a time per shard | 1 | Keeps order, and stays near the `TransformData` limit |
| CSV per call | 400 KB | DTA allows 500 KB |
| Entries per HealthLake request | 200 | HealthLake allows 500 |
| Provenance | Off | It would add two resources for every call |
| Starting point | Oldest record in the stream | Changes sent before the loader existed are loaded too |

`TransformData` allows 1 call per second for the whole account by default. Request an increase before you add shards.

`TransformData` always uses the **draft** of the DTA profile, so saving a draft changes the live pipeline immediately. If a draft is broken, DTA can reject every row, and they all go to the dead-letter queue. Set the profile with `dta_profile_id` in `terraform.tfvars`.

## Follow a change

Run these from `infra/terraform`, with your names in place of `<prefix>` (`healthlake-cdc-dev` by default).

```bash
export AWS_PROFILE=<profile> AWS_REGION=us-east-1
aws logs tail /aws/lambda/<prefix>-loader --since 1h --follow
```

Each batch logs one line of counts, never row contents:

```json
{"received": 15, "nothing_to_do": 1, "already_applied": 0, "unchanged": 0, "written": 1, "deleted": 2, "max_lag_seconds": 2.4}
```

| Count | Meaning |
| --- | --- |
| `received` | Records in the batch |
| `not_mapped` | Changes to tables that aren't loaded yet |
| `written_back` | Requests that [came from HealthLake](healthlake_to_postgres.md), so they aren't sent back |
| `nothing_to_do` | Deleted rows that own no resource |
| `already_applied` | Changes skipped because a newer or equal one was written before |
| `unchanged` | Resources that already had this content |
| `written`, `deleted` | Resources sent to HealthLake and accepted |
| `dead_letter` | Records sent to the dead-letter queue |
| `max_lag_seconds` | Longest time from database commit to HealthLake in this batch |

Counts can add up to less than `received`, because several changes to one row count once. A count that isn't shown is zero.

List the versions of a resource from the repository root with `dta.py`, which [isn't in this repository](dta_profile.md). A deleted resource can't be read:

```bash
DTA=.claude/skills/healthlake-data-transformation/scripts/dta.py
uv run $DTA fhir --datastore-id "$(terraform -chdir=infra/terraform output -raw healthlake_datastore_id)" "Patient/<id>/_history"
```

See whether anything is waiting or failed:

```bash
aws lambda list-event-source-mappings --function-name <prefix>-loader \
  --query 'EventSourceMappings[].[State,LastProcessingResult]'
aws sqs get-queue-attributes --queue-url "$(terraform output -raw dead_letter_queue_url)" \
  --attribute-names ApproximateNumberOfMessages
```

In CloudWatch, the function's `IteratorAge` metric is how far behind the loader is. If it keeps growing, the loader is failing or too slow.

The dead-letter queue and the positions table contain patient data or ids. Treat them as PHI, and don't copy messages into tickets or chat.

## Test it

1. Start the [DMS simulator](infrastructure.md#simulate-dms).
2. Run the changes in [sql/04_cdc_test.sql](../sql/04_cdc_test.sql) one step at a time.
3. Watch the log, and read the resource in HealthLake after each step.
4. Drop the simulator's replication slot.

On 2026-12-28 every step gave the expected result in AWS, and an old change sent again was skipped. Changes were in HealthLake 0.6 to 4.2 seconds after the database commit, with one change at a time and the simulator in place of DMS. That shows the pipeline works, not how fast it is under load.

## Not covered yet

- An outage of DTA or HealthLake in AWS. The handling was only tested locally.

- ExplanationOfBenefit and CoverageEligibilityResponse, which need rows from several tables.
- A change to a row's primary key. The old resource stays in HealthLake.
- Alarms on `IteratorAge` and the dead-letter queue.
- A tool to send dead-letter messages through again.
- Behaviour with several shards and a realistic change rate.
