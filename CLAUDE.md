# CLAUDE.md

Validates a CDC pipeline: RDS PostgreSQL → DMS → Kinesis Data Streams → Lambda → DTA `TransformData` → HealthLake. Architecture, validation questions and open decisions are in the README:

@README.md

## Rules

- **This repo is public.** Never write client names, SOW or email content, AWS account IDs, ARNs with account IDs, or credentials into any file, commit message or PR.
- **Synthetic data only.** Treat converted output, drift reports, DLQ payloads and Lambda logs as if they held PHI: don't commit them, and don't log row contents.
- **Never run `terraform apply` or `terraform destroy`.** Run `terraform plan -out=main.tfplan`, summarise the changes and cost, and give the user the command. The user applies, even when they ask for resources to be created.
- **Confirm before anything else billable or destructive.** HealthLake data stores, DMS, RDS and Kinesis bill while idle.
- **Don't settle an open decision silently.** If a task depends on one in the README, ask. When it's decided, update the README.
- Never commit Terraform state, `*.tfvars` with real values, `out/` or `dta-jobs/`. Extend `.gitignore` before creating any of them.

## Design constraints

Settled; raise it with the user before departing from any of these.

- Firehose is an archive-only second consumer. Never put it on the conversion path.
- **Streaming tables are a side branch too**: append-only, and a few minutes behind. Kinesis allows one streaming table per stream, on-demand streams only, so `src/route_changes.py` copies each change to its table's stream. Don't split the shared stream to avoid the router: it keeps a patient's changes in order across tables.
- **Partition key is the patient id**, so all of a patient's rows stay in order on one shard. DMS uses the primary key by default, so this needs an object-mapping rule.
- **Set the FHIR `id` from the source key** and write references as literals (`Patient/<id>`). Generated ids differ between bulk jobs, sync calls and data stores, so streaming would duplicate the initial load.
- **Every write replaces the whole resource.** Send complete current rows, including all child rows for aggregated resources.
- **DTA has no delete.** Turn CDC deletes into FHIR `DELETE` calls.
- **Only Claims flow back** from HealthLake to the database, through a Subscription, EventBridge and SQS. The loader must never write a Claim, and it skips rows with `source_system = 'HEALTHLAKE'`; otherwise a request could loop.
- **Replays need a version guard**, so an old change never overwrites a newer one. The loader keeps the last position written to each resource in DynamoDB.

## TransformData behaviour to code for

- It always converts with the profile's **draft**, while bulk jobs use the latest **published** version. Give the pipeline its own profile, written only by CI, and keep its draft identical to the published version.
- A 200 can be missing rows. Send `DriftDetectionEnabled: true` and check that each input row produced the expected resource id. Send misses to the DLQ with their payload.
- `CsvInput` keys must match the mapping's `tableName` exactly (case-sensitive), or nothing converts and the call still returns 200.
- Default limits: 1 call per second per account and Region, shared by all callers; 500 KB of CSV and 20 tables per call. Fill calls through batch size and batching window, limit concurrency (shards × `ParallelizationFactor`), and retry 429 with jittered backoff.
- Set `ProvenanceEnabled: false` on the streaming path. Otherwise every call adds new Provenance and DocumentReference resources.
- Never report a permanently bad record as a batch item failure while retries are unlimited: it blocks the shard. Send it to the DLQ in code.
- The event source mapping's own on-failure message has metadata only, not the payload.

Tested event source mapping settings and failure handling: `.claude/skills/healthlake-data-transformation/references/streaming-cdc.md`.

## PostgreSQL and DMS

- CDC needs `rds.logical_replication = 1`, a static parameter that requires a reboot.
- A stopped DMS task leaves its replication slot holding WAL, which can fill the source's storage. Alarm on slot lag and free storage, and drop unused slots.
- With the default replica identity, PostgreSQL logs only the primary key for a deleted row, so the patient id partition key would be missing from delete events. `sql/02_cdc.sql` sets `REPLICA IDENTITY FULL` to fix that, at the cost of more WAL. DMS does not support it with the `pglogical` plugin. Still to confirm: that DMS puts the key on deletes.
- `src/simulate_dms.py` stands in for DMS until it can be deployed. It leaves a replication slot behind: drop it with `--drop-slot` after testing. Its records follow the documented format, so "Real DMS output works" stays open.

## Tooling

- **Terraform** for infrastructure. The `aws` provider has no HealthLake data store resource (checked 2026-12-23); use `awscc_healthlake_fhir_datastore`.
- **DTA profiles as code:** use `scripts/dta.py` in the DTA skill to pull, push, diff, lint and preview. `TransformData` is REST-only, so the AWS CLI, boto3 and the AWS MCP server can't call it; Lambda must send a SigV4-signed request.
- DTA is in preview and its behaviour has changed between releases. Verify against the live service or current docs rather than memory.

| Task | Skill |
| --- | --- |
| DTA profiles, conversion, streaming | `healthlake-data-transformation` |
| Terraform code, tests, modules | `terraform:terraform-style-guide`, `terraform:terraform-test`, `terraform:refactor-module` |
| IAM roles and policies | `aws-iam` |
| Lambda and event source mappings | `aws-serverless` |
| Alarms, metrics, dashboards | `aws-observability` |

- **AWS access:** use the profile in `infra/terraform/terraform.tfvars`. The AWS MCP server may be signed in to a different account, so check `sts get-caller-identity` before using it for anything account-specific.

## Commands

### Synthetic data

Full guide: `docs/synthetic_data.md`.

```bash
uv sync
scripts/get_synthea.sh
scripts/run_synthea.sh
uv run src/build_mock.py
scripts/with_rds.sh scripts/load_postgres.sh    # tunnel to RDS, then load
scripts/load_healthlake.sh                      # initial load into HealthLake
```

- Keep the requirements and steps in the README in step with the tools the scripts use.
- Run Python with `uv run` and add dependencies with `uv add`.
- Output must be identical on every run: ids come from `uid()`, random choices from `h()`. Never use `random`, `uuid4()` or the current time in the generator.
- `sql/01_schema.sql` is the source of truth for columns. Every table needs `member_id`, the Kinesis partition key. Keep `cdc_tables` and `streaming_tables` in `infra/terraform/variables.tf` in step with the tables, and run `uv run src/build_stream_schemas.py` after changing columns.
- Generated files stay in `data/`, which is gitignored.

### DTA profile

Full guide: `docs/dta_profile.md`. Keep `dta/profile/` identical to the profile's draft, and preview every change before publishing. The live loader uses the draft, so a push changes it at once. When a table's resources or id columns change, update `TABLES` in `src/load_healthlake.py` too.

### Loader (Kinesis to HealthLake)

Full guide: `docs/cdc_to_healthlake.md`. Update it when `src/load_healthlake.py` or `infra/terraform/loader.tf` changes.

### Write-back (HealthLake to PostgreSQL)

Full guide: `docs/healthlake_to_postgres.md`. Update it when `src/write_back.py`, `src/claim_subscription.py` or `infra/terraform/write_back.tf` changes. Run `scripts/build_write_back.sh` after changing the code if the function is deployed.

### Terraform

Full guide: `docs/infrastructure.md`. Update it when the Terraform workflow, files or conventions change.

Run from `infra/terraform`. First copy `terraform.tfvars.example` to `terraform.tfvars` (gitignored) and fill it in.

```bash
aws sso login --profile <profile>
terraform init
terraform fmt -check -recursive && terraform validate
terraform plan -out=main.tfplan
```

- State is local. DMS and its variables, outputs and network rules are commented out until needed; `docs/infrastructure.md` lists what to uncomment together.
- The database is private. Reach it with `scripts/with_rds.sh <command>`, for example `scripts/with_rds.sh psql`.
