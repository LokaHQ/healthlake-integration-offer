# healthlake-integration-offer

Validates a streaming pipeline that replicates a relational healthcare database into an AWS HealthLake FHIR R4 data store, using synthetic data.

**Status:** the source database, its synthetic data and a DTA profile for four of the six tables are in place. DMS, Kinesis and the HealthLake data store are written in Terraform but commented out, and the Lambda function isn't built yet. Region: `us-east-1`. See [how to deploy and extend it](docs/infrastructure.md).

**Data:** six prior authorization tables generated with Synthea. See [synthetic data](docs/synthetic_data.md) and [how the tables map to FHIR](docs/dta_profile.md).

## Architecture

```mermaid
flowchart LR
    RDS[(RDS PostgreSQL)] --> DMS[AWS DMS<br/>CDC]
    DMS --> KDS[Kinesis Data Streams]
    KDS --> FN[Lambda]
    FN <-->|CSV in, FHIR out| DTA[DTA<br/>TransformData]
    FN --> HL[(HealthLake)]
    FN -->|failed records| DLQ[SQS dead-letter queue]
    KDS -.->|optional| FH[Data Firehose]
    FH -.-> S3[(S3 archive)]
```

1. **Capture:** DMS reads row changes from the database and puts them on Kinesis.
2. **Convert:** Lambda batches the changes, adds related rows, and calls `TransformData`, the synchronous API of the HealthLake Data Transformation Agent (DTA).
3. **Load:** Lambda checks that every row was converted, then writes to HealthLake. Source deletes become FHIR `DELETE` calls.
4. **Archive (optional):** Firehose copies the raw stream to S3 for replay.

A DTA bulk job over CSV files in S3 does the initial load.

Lambda reads Kinesis directly instead of going through Firehose and S3. In AWS's tests this was faster (1.1 s against 3.8 s at the median, from stream to HealthLake) and kept updates in order after an outage.

## What to validate

- [ ] Real DMS output works end to end
- [ ] Resources can be built from several tables
- [ ] Deletes reach HealthLake
- [ ] Multiple shards work at a realistic change rate, within the `TransformData` limit (default 1 call per second)
- [ ] Updates stay in order through an outage and a replay
- [ ] Rows dropped by DTA are detected
- [ ] Streamed updates replace resources from the initial load, without duplicates
- [ ] Lag from database commit to HealthLake is measured

## Open decisions

- Where Lambda gets related rows: the source database, or a copy such as DynamoDB. ExplanationOfBenefit and CoverageEligibilityResponse need them joined before DTA
- How to export the initial load as one CSV per table, named after the table
- How to avoid missing changes between the initial load and streaming
- Target lag and peak change rate
- Whether the first version includes the S3 archive
