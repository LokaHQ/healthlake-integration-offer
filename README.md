# healthlake-integration-offer

Validates a streaming pipeline that replicates a relational healthcare database into an AWS HealthLake FHIR R4 data store, using synthetic data.

**Status:** the source database, its synthetic data, a DTA profile for four of the six tables and a HealthLake data store with the initial load are in place, with a Kinesis stream and its S3 archive. Simulated database changes reach [HealthLake](docs/cdc_to_healthlake.md), the S3 archive and the streaming tables. DMS is written in Terraform but commented out; until it can be deployed, [a script stands in for it](docs/infrastructure.md#simulate-dms). Region: `us-east-1`. See [how to deploy and extend it](docs/infrastructure.md).

**Data:** six prior authorization tables generated with Synthea. See [synthetic data](docs/synthetic_data.md) and [how the tables map to FHIR](docs/dta_profile.md).

## Architecture

```mermaid
flowchart LR
    RDS[(RDS PostgreSQL)] --> DMS[AWS DMS<br/>CDC]
    DMS --> KDS[Kinesis Data Streams]
    KDS --> FN[Lambda]
    FN <-->|CSV in, FHIR out| DTA[DTA<br/>TransformData]
    FN --> HL[(HealthLake)]
    FN <-->|last position written| DB[(DynamoDB)]
    FN -->|failed records| DLQ[SQS dead-letter queue]
    KDS --> FH[Data Firehose]
    FH --> S3[(S3 archive)]
    KDS --> RT[Lambda<br/>router]
    RT --> TS[Kinesis<br/>one stream per table]
    TS --> ST[(Streaming tables<br/>Iceberg on S3 Tables)]
```

1. **Capture:** DMS reads row changes from the database and puts them on Kinesis.
2. **Convert:** Lambda batches the changes, skips any that were already applied, and calls `TransformData`, the synchronous API of the HealthLake Data Transformation Agent (DTA).
3. **Load:** Lambda checks that every row was converted, then writes to HealthLake. Source deletes become FHIR `DELETE` calls. See [how the loader works](docs/cdc_to_healthlake.md).
4. **Archive:** Firehose copies the raw stream to S3 as a history of every change.
5. **Query:** a router Lambda copies each change to a stream for its table, and Kinesis delivers each stream to its own [streaming table](https://aws.amazon.com/about-aws/whats-new/2026/08/kinesis/data-delivery-s3-tables/), an Apache Iceberg table that can be queried with SQL.

A DTA bulk job over CSV files in S3 does the initial load.

The streaming tables are a side branch, not a step towards HealthLake. They hold one row per change, including deletes, and never update a row in place. New changes take at least 5 minutes to appear.

Each table has its own stream because Kinesis allows only one streaming table per stream. The shared stream stays, because it keeps all of a patient's changes in order for HealthLake.

Lambda reads Kinesis directly instead of going through Firehose and S3. In AWS's tests this was faster (1.1 s against 3.8 s at the median, from stream to HealthLake) and kept updates in order after an outage.

## What to validate

Checked items were tested in AWS with simulated DMS records.

- [ ] Real DMS output works end to end
- [ ] Resources can be built from several tables
- [x] Deletes reach HealthLake
- [ ] Multiple shards work at a realistic change rate, within the `TransformData` limit (default 1 call per second)
- [ ] Updates stay in order through an outage and a replay
- [ ] Rows dropped by DTA are detected
- [x] Streamed updates replace resources from the initial load, without duplicates
- [ ] Lag from database commit to HealthLake is measured
- [ ] Every change reaches its streaming table, including deletes

## Open decisions

- Where Lambda gets related rows: the source database, or a copy such as DynamoDB. ExplanationOfBenefit and CoverageEligibilityResponse need them joined before DTA
- How to export the initial load as one CSV per table, named after the table
- How to avoid missing changes between the initial load and streaming
- Target lag and peak change rate
