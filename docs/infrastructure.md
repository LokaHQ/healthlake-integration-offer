# Infrastructure

How to deploy the pipeline's AWS resources with Terraform, add new ones, and remove them. The code is in [infra/terraform](../infra/terraform).

**Active now:** the network, the PostgreSQL database, its secret, a bastion to reach it, the buckets, key and role for DTA, the HealthLake data store, the Kinesis stream with its S3 archive and dead-letter queue, the streaming tables with the Lambda that feeds them, the [loader](cdc_to_healthlake.md) that writes changes to HealthLake, and the event bus and queues that [send new requests back to the database](healthlake_to_postgres.md). DMS is written but commented out until we need it.

> **Cost:** the active resources cost roughly $0.62 an hour (about $15 a day), even when idle. The HealthLake data store is $0.27 of that, and the six streams for the streaming tables are $0.24. The loader and the write-back add almost nothing while idle. DMS adds about $0.06 an hour. [Destroy the stack](#destroy) when you don't need it.

## Set up

Install the [requirements](../README.md#requirements) first. The README also has the [full sequence](../README.md#run-it-yourself), from generating the data to streaming changes.

Run every command in this guide from `infra/terraform`.

1. Create your variables file and fill in the account ID, the AWS profile and the ID of the [DTA profile](dta_profile.md). If the account has no profile yet, `scripts/create_dta_profile.sh` creates one and prints its ID:

   ```bash
   cp terraform.tfvars.example terraform.tfvars
   ```

2. Sign in and check that you are in the right account:

   ```bash
   aws sso login --profile <profile>
   aws sts get-caller-identity --profile <profile>
   ```

3. Download the providers:

   ```bash
   terraform init
   ```

`terraform.tfvars` is gitignored. This repository is public, so never put account IDs or profile names in a committed file.

## Deploy

1. Create a plan and read it. A first deployment should only add resources:

   ```bash
   terraform plan -out=main.tfplan
   ```

2. Apply that exact plan. Billing starts here:

   ```bash
   terraform apply main.tfplan
   ```

   HealthLake is the slow part: it took 15 minutes in one run and 48 in another. Don't interrupt Terraform, or you can be left with a data store that bills but isn't in the state.

3. See the endpoints and IDs:

   ```bash
   terraform output
   ```

State is stored in a local file, `terraform.tfstate`. Only the person who applied can update or destroy the stack, so don't delete that file while resources exist.

### Reach the database

The database has no public access. `scripts/with_rds.sh` opens a temporary Session Manager tunnel through the bastion, runs one command, and closes the tunnel. From the repository root:

```bash
scripts/with_rds.sh psql                        # interactive session
scripts/with_rds.sh scripts/load_postgres.sh    # load the synthetic data
```

To use a SQL client such as Beekeeper Studio, run the script with no command. It prints the connection settings and holds the tunnel open until you press Ctrl+C. AWS closes idle tunnels after 20 minutes by default, so run it again if the connection drops.

```bash
scripts/with_rds.sh
```

Copy the password to the clipboard (macOS) without printing it:

```bash
aws secretsmanager get-secret-value --profile <profile> --region us-east-1 \
  --secret-id "$(terraform -chdir=infra/terraform output -raw database_secret_arn)" \
  --query SecretString --output text | python3 -c 'import json,sys; print(json.load(sys.stdin)["password"], end="")' | pbcopy
```

The script reads the credentials from Secrets Manager. See [synthetic_data.md](synthetic_data.md) for what the load does.

### Load HealthLake

The initial load converts the synthetic data with the DTA profile and imports it. From the repository root:

```bash
scripts/load_healthlake.sh
```

It covers the four tables in the profile and uses its latest **published** version. The import takes a few minutes. Running it again replaces the same resources, but it doesn't remove resources that streaming added.

Load HealthLake before you stream changes. A later load puts the original rows back over newer ones.

### Simulate DMS

[src/simulate_dms.py](../src/simulate_dms.py) reads committed changes from PostgreSQL and sends them to Kinesis in the DMS format, for when DMS can't be deployed. Run it from the repository root and leave it running while you change data:

```bash
export AWS_PROFILE=<profile> AWS_REGION=us-east-1
scripts/with_rds.sh uv run src/simulate_dms.py --stream "$(terraform -chdir=infra/terraform output -raw cdc_stream_name)"
```

It captures changes made after its first run. [sql/04_cdc_test.sql](../sql/04_cdc_test.sql) has changes to try. When you finish, drop its replication slot, or PostgreSQL keeps every later change and can run out of storage:

```bash
scripts/with_rds.sh uv run src/simulate_dms.py --drop-slot
```

Firehose writes the same records to the archive bucket within about a minute, under `changes/<year>/<month>/<day>/<hour>/` in UTC.

### Streaming tables

Every change also lands in an Apache Iceberg table in S3 Tables, one per source table, in the namespace `prior_auth_changes`:

```text
shared stream → router Lambda → one stream per table → channel → streaming table
```

The router is [src/route_changes.py](../src/route_changes.py). A channel is the Kinesis resource that creates a table and delivers a stream to it.

- **Each row is one change.** It has the source columns plus `cdc_operation`, `cdc_commit_ts`, `cdc_stream_position` and `cdc_transaction_id`. Updates and deletes add rows; nothing is changed in place.
- **To get the current rows,** take the row with the highest `cdc_stream_position` for each primary key, and leave out keys whose latest operation is `delete`. This also removes the duplicates that a Lambda retry can create.
- **Changes take a few minutes to appear.** They took about 4 minutes in our tests. The delivery interval is set to 5 minutes, the shortest Kinesis allows.

Check the channels and tables:

```bash
export AWS_PROFILE=<profile> AWS_REGION=us-east-1
aws kinesis list-channels
aws s3tables list-tables --table-bucket-arn "$(terraform output -raw table_bucket_arn)"
```

#### Query them with Athena

1. Open the [Athena query editor](https://console.aws.amazon.com/athena/home?region=us-east-1#/query-editor) and choose the workgroup `<prefix>-changes`.
2. Choose the catalog `s3tablescatalog/<prefix>-tables` and the database `prior_auth_changes`.
3. Run a query. This one shows every change to members, oldest first:

   ```sql
   SELECT cdc_commit_ts, cdc_operation, member_id, address_line, city
   FROM "s3tablescatalog/healthlake-cdc-dev-tables"."prior_auth_changes"."member"
   ORDER BY cdc_stream_position;
   ```

   This one shows the latest state of each row, without deleted rows and duplicates:

   ```sql
   SELECT * FROM (
     SELECT *, row_number() OVER (PARTITION BY member_id ORDER BY cdc_stream_position DESC) AS newest
     FROM "s3tablescatalog/healthlake-cdc-dev-tables"."prior_auth_changes"."member"
   )
   WHERE newest = 1 AND cdc_operation <> 'delete';
   ```

   For another table, replace `member_id` with its primary key, such as `coverage_id`.

- **The tables have no initial load.** They hold only the changes made while the stream was running, so the latest state covers only rows that changed.
- **A table appears after its first change.** Until then, queries on it fail because it doesn't exist.
- **Filter on `cdc_commit_ts` when you can.** The tables are partitioned by its hour, so Athena reads less data.
- **Results** are kept by Athena for 24 hours. The workgroup stops any query that would scan more than 10 GB.

Athena finds the tables through the Glue catalog `s3tablescatalog`, which shows every S3 table bucket in the account and Region. Only one can exist. If your account already has it, set `create_s3_tables_catalog = false` in `terraform.tfvars`. Otherwise this stack owns it, and destroying the stack removes Athena access to other table buckets too, but not their data.

If changes are missing, look in this order:

1. **Router:** the log group `/aws/lambda/<prefix>-router` has the number of changes routed to each table. Changes it can't read go to the dead-letter queue.
2. **Channel:** in CloudWatch, `AWS/Kinesis` has `DeliveryToIceberg.SuccessfulRowCount` and `DeliveryToIceberg.FailedRowCount`. Errors are in the log group `/aws/kinesis/<prefix>-streaming-tables`.
3. **Rejected records:** the archive bucket lists them under `streaming-tables-errors/`, without their contents.

**To pay for fewer streams,** remove tables from `streaming_tables` in `variables.tf`. `[]` turns the feature off.

**When a source column changes,** run `uv run src/build_stream_schemas.py` from the repository root. Kinesis can't change the columns of an existing table, so Terraform replaces its channel. A channel can't write to a table that already exists either, so delete the old table before you apply. This loses its history, but the S3 archive still has every change:

```bash
aws s3tables delete-table --table-bucket-arn "$(terraform output -raw table_bucket_arn)" \
  --namespace prior_auth_changes --name <table>
```

### Turn on DMS

DMS is commented out. Every line of a commented block starts with `# `, so select the block and use your editor's toggle-comment command.

- `dms.tf`
- the commented parts of `network.tf`, `variables.tf` and `outputs.tf`

Then run `terraform init`, and plan and apply as above.

The DMS task covers the six tables in [synthetic_data.md](synthetic_data.md) and is created stopped. Load the data before you start it: it streams changes made after it starts, not the rows already there. To replicate other tables, change `cdc_tables` in `variables.tf`.

**Check first:** DMS can't run in an account whose organization policies block untagged network interfaces. DMS creates its network interface without tags, through `dms-vpc-role`, and tagging the replication instance doesn't change that. We tested this on 2026-12-28: the instance ended in the `incompatible-network` state, and CloudTrail showed `CreateNetworkInterface` denied by a service control policy. Ask the policy's owner to exempt `dms-vpc-role` before you deploy DMS.

## Add a new resource

1. **Pick the file** for the part of the pipeline it belongs to. Create a new file for a new part, such as `alarms.tf`.

   | File | Contents |
   | --- | --- |
   | `network.tf` | VPC, subnets, security groups, VPC endpoints (the ones for DMS are commented out) |
   | `bastion.tf` | Private instance used to reach the database, and its role |
   | `database.tf` | PostgreSQL database and its secret |
   | `dms.tf` | DMS roles, instance, endpoints and task (commented out) |
   | `streaming.tf` | Kinesis stream and dead-letter queue |
   | `loader.tf` | Lambda that writes changes to HealthLake, and its positions table |
   | `write_back.tf` | Event bus, queues and Lambda that write HealthLake Claims to the database (the function is off by default) |
   | `archive.tf` | Firehose and the bucket that keeps every change |
   | `streaming_tables.tf` | Table bucket, and the router, streams, schemas and channels that fill it |
   | `athena.tf` | Glue catalog and workgroup to query the streaming tables with Athena |
   | `schemas/` | Column definitions of the streaming tables, generated from `sql/01_schema.sql` |
   | `dta.tf` | KMS key and its policy, buckets and role for DTA jobs |
   | `healthlake.tf` | FHIR data store |
   | `variables.tf`, `outputs.tf` | Inputs and outputs, in alphabetical order |
   | `locals.tf`, `providers.tf`, `terraform.tf` | Shared values, provider settings, versions |

2. **Write the resource.** Start names with `local.name_prefix`, and refer to other resources instead of copying their names or ARNs. For example, an alarm for low storage on the database:

   ```hcl
   resource "aws_cloudwatch_metric_alarm" "database_storage" {
     alarm_name          = "${local.name_prefix}-database-storage"
     alarm_description   = "Less than 2 GiB of database storage left"
     namespace           = "AWS/RDS"
     metric_name         = "FreeStorageSpace"
     statistic           = "Minimum"
     comparison_operator = "LessThanThreshold"
     threshold           = 2147483648
     period              = 300
     evaluation_periods  = 1

     dimensions = {
       DBInstanceIdentifier = aws_db_instance.main.identifier
     }
   }
   ```

3. **Add a variable** for anything that may change between deployments, and an output for anything other tools need. Both need a description.

4. **Check it:**

   ```bash
   terraform fmt -recursive
   terraform validate
   terraform plan -out=main.tfplan
   ```

5. **Read the plan before applying.** Stop if it says `must be replaced` or `will be destroyed` for something you did not mean to change. Replacing the database or the data store deletes its data.

6. **Commit** the `.tf` files, and `.terraform.lock.hcl` if it changed.

### Conventions

- **Tags:** the `aws` provider adds the project tags. Resources from `awscc` need them set explicitly, as in `healthlake.tf`.
- **Providers:** use `aws`. Use `awscc` only when `aws` lacks the resource, as with the HealthLake data store and Kinesis channels.
- **Secrets:** keep them out of state by using write-only arguments, as in `database.tf`.
- **IAM:** allow only the actions and resources needed.
- **Private network:** there is no internet access from the VPC. Anything inside it that calls an AWS service needs a VPC endpoint; add interface endpoints to the list in `network.tf`.

## Destroy

This permanently deletes the database, the FHIR data store, the streaming tables, and the DTA and archive buckets with everything in them:

```bash
terraform plan -destroy -out=destroy.tfplan
terraform apply destroy.tfplan
```

Then check that nothing is left:

```bash
terraform state list
```

An empty result means every resource is gone. AWS deletes the KMS key after a 7-day waiting period.

If DMS was on: `dms-vpc-role` and `dms-cloudwatch-logs-role` are shared by all DMS use in the account. If another project has started using DMS there, don't destroy them with this stack.

## Troubleshooting

| Problem | Fix |
| --- | --- |
| `No valid credential sources` or an expired token | Run `aws sso login --profile <profile>` |
| `AWS account ID not allowed` | The profile and `aws_account_id` in `terraform.tfvars` are for different accounts |
| A DMS role already exists | Another project created it. Import it, for example `terraform import aws_iam_role.dms_vpc dms-vpc-role` |
| `The tunnel to the bastion failed` | Read the AWS error above it. Check that the stack is up and your SSO session is valid. A new bastion needs a minute or two before it accepts connections |
| `Port 15432 is in use` | Close the other tunnel, or set `LOCAL_PORT` to another port |
| `explicit deny in a service control policy` | An organization policy blocks the request, often because of a missing tag. Ask the policy's owner |
| DMS reports that a role is missing or not configured during the first apply | New IAM roles take a moment to become usable. Plan and apply again |
| `psql: command not found` | Install the PostgreSQL client and add it to your `PATH`. See the [requirements](../README.md#requirements) |
| `Saved plan is stale` | Something changed since the plan was made. Plan again |
