# healthlake-integration-offer

Validates a streaming pipeline that replicates a relational healthcare database into an AWS HealthLake FHIR R4 data store, using synthetic data.

**Status:** the source database, its synthetic data, a DTA profile for four of the six tables and a HealthLake data store with the initial load are in place, with a Kinesis stream and its S3 archive. Simulated database changes reach [HealthLake](docs/cdc_to_healthlake.md), the S3 archive and the streaming tables, which can be [queried with Athena](docs/infrastructure.md#query-them-with-athena). DMS is written in Terraform but commented out; until it can be deployed, [a script stands in for it](docs/infrastructure.md#simulate-dms). The way back, from HealthLake to the database, [works too](docs/healthlake_to_postgres.md), with the write-back running on your machine instead of in Lambda. Region: `us-east-1`. See [how to deploy and extend it](docs/infrastructure.md).

**Data:** six prior authorization tables generated with Synthea. See [synthetic data](docs/synthetic_data.md) and [how the tables map to FHIR](docs/dta_profile.md).

## Requirements

**AWS**

- An account where you can create the resources in [infra/terraform](infra/terraform), including IAM roles and KMS keys. Sign in with an AWS SSO profile.
- Access to the HealthLake Data Transformation Agent (DTA) in `us-east-1`. It is in preview, so ask your AWS account team.
- A budget of about $15 a day while the stack is running, even when idle.

**On your machine**

| Tool | Version | Used for |
| --- | --- | --- |
| [Terraform](https://developer.hashicorp.com/terraform/install) | 1.11 or later | Creating the AWS resources |
| [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | A recent v2 (tested with 2.39.1) | Signing in and running the scripts |
| [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) | Any recent | Reaching the private database |
| `psql` (PostgreSQL client) | Tested with 17 | Loading and changing the source data |
| [uv](https://docs.astral.sh/uv/) | Any recent | Running Python. It installs Python 3.13 and the packages in `pyproject.toml` |
| Java | 17 or later | Generating the synthetic patients |

The scripts also use `bash`, `curl`, `nc` and `python3`, which macOS and most Linux systems have. They were tested on macOS only.

On macOS with [Homebrew](https://brew.sh):

```bash
brew install hashicorp/tap/terraform awscli uv libpq openjdk
brew install --cask session-manager-plugin
export PATH="$(brew --prefix libpq)/bin:$(brew --prefix openjdk)/bin:$PATH"
```

Add the last line to your shell profile to keep it. Homebrew doesn't put `psql` or `java` on your `PATH` by itself.

## Run it yourself

Run these from the repository root.

1. **Generate the data:**

   ```bash
   uv sync
   scripts/get_synthea.sh
   scripts/run_synthea.sh
   uv run src/build_mock.py
   ```

2. **Sign in and create the DTA profile.** Do this once per account:

   ```bash
   export AWS_PROFILE=<profile> AWS_REGION=us-east-1
   aws sso login
   scripts/create_dta_profile.sh
   ```

3. **Set your values.** Copy the example file, then fill in the account ID, the AWS profile and the DTA profile ID from step 2:

   ```bash
   cp infra/terraform/terraform.tfvars.example infra/terraform/terraform.tfvars
   ```

4. **Create the AWS resources.** Billing starts here. HealthLake took from 15 to 50 minutes in our runs, so let it finish:

   ```bash
   cd infra/terraform
   terraform init
   terraform plan -out=main.tfplan
   terraform apply main.tfplan
   cd ../..
   ```

5. **Load the database and HealthLake:**

   ```bash
   scripts/with_rds.sh scripts/load_postgres.sh
   scripts/load_healthlake.sh
   ```

   The import should report 4,025 resources and no errors.

6. **Stream some changes.** Start the [DMS simulator](docs/infrastructure.md#simulate-dms), then [run the test changes](docs/cdc_to_healthlake.md#test-it).

7. **Send a request back.** [Turn on the write-back](docs/healthlake_to_postgres.md#turn-it-on), then write a test Claim to HealthLake.

8. **[Destroy the stack](docs/infrastructure.md#destroy)** when you finish, to stop paying for it. The DTA profile stays, so you can skip step 2 next time.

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
    ST --> AT[Athena<br/>SQL queries]
    HL -.->|new requests| EB[EventBridge<br/>and SQS]
    EB -.-> WB[Write-back]
    WB -.-> RDS
```

1. **Capture:** DMS reads row changes from the database and puts them on Kinesis.
2. **Convert:** Lambda batches the changes, skips any that were already applied, and calls `TransformData`, the synchronous API of the HealthLake Data Transformation Agent (DTA).
3. **Load:** Lambda checks that every row was converted, then writes to HealthLake. Source deletes become FHIR `DELETE` calls. See [how the loader works](docs/cdc_to_healthlake.md).
4. **Archive:** Firehose copies the raw stream to S3 as a history of every change.
5. **Query:** a router Lambda copies each change to a stream for its table, and Kinesis delivers each stream to its own [streaming table](https://aws.amazon.com/about-aws/whats-new/2026/08/kinesis/data-delivery-s3-tables/), an Apache Iceberg table that can be queried with SQL in Athena.
6. **Write back:** when a prior authorization request (a FHIR `Claim`) is written to HealthLake, a FHIR Subscription sends its id through EventBridge and SQS, and the write-back adds it to the source database. Nothing else flows this way. See [how the write-back works](docs/healthlake_to_postgres.md).

A DTA bulk job over CSV files in S3 does the initial load.

The streaming tables are a side branch, not a step towards HealthLake. They hold one row per change, including deletes, and never update a row in place. New changes take a few minutes to appear.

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
- [x] Every change reaches its streaming table, including deletes
- [x] A Claim written to HealthLake reaches the source database once, and doesn't come back
- [ ] The write-back runs as a Lambda function in the VPC

## Open decisions

- Where Lambda gets related rows: the source database, or a copy such as DynamoDB. ExplanationOfBenefit and CoverageEligibilityResponse need them joined before DTA
- How to export the initial load as one CSV per table, named after the table
- How to avoid missing changes between the initial load and streaming
- Target lag and peak change rate
