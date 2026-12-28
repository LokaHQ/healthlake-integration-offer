# Synthetic data

A small prior authorization database: 231 members, their insurance coverage, and 354 authorization requests with decisions and eligibility checks. It is generated from [Synthea](https://github.com/synthetichealth/synthea) patients and contains no real people.

## Generate it

You need Java 17 or later and [uv](https://docs.astral.sh/uv/). Run from the repository root:

```bash
uv sync
scripts/get_synthea.sh      # downloads Synthea 4.0.0 (about 200 MB)
scripts/run_synthea.sh      # simulates the patients
uv run src/build_mock.py    # writes the six tables to data/mock/
```

Every run gives identical files, so teammates can generate the data instead of sharing it. Everything goes under `data/`, which is gitignored.

To change the as-of date (2026-12-08), change `END_DATE` in `run_synthea.sh` and `--today` in `build_mock.py` together.

## Load it into the database

Deploy the database first ([infrastructure.md](infrastructure.md#deploy)). Then, from the repository root:

```bash
scripts/with_rds.sh scripts/load_postgres.sh
```

`with_rds.sh` opens a tunnel to the private database. `load_postgres.sh` **drops and recreates** the `prior_auth` schema, creates the six tables, loads them, and sets full row images for change capture.

To load another PostgreSQL database, set `PGURL` and run `load_postgres.sh` on its own:

```bash
PGURL="postgresql://<user>:<password>@<host>:5432/<database>" scripts/load_postgres.sh
```

Once DMS is running, a reload sends every row through the pipeline again.

## Tables

The columns are defined in [sql/01_schema.sql](../sql/01_schema.sql), in the `prior_auth` schema.

| Table | Rows | One row is | Target FHIR resource |
| --- | --- | --- | --- |
| `member` | 231 | A patient | Patient |
| `coverage` | 1,360 | One period with one payer | Coverage |
| `prior_authorization` | 354 | A request for one service | ExplanationOfBenefit, with `decision` |
| `decision` | 354 | The current decision on a request | ExplanationOfBenefit, with `prior_authorization` |
| `eligibility_request` | 354 | The coverage check made when a request arrives | CoverageEligibilityRequest |
| `eligibility_response` | 354 | The payer's answer to that check | CoverageEligibilityResponse |

Payers, facilities and providers have no table of their own. Their columns would become Organization and Practitioner resources. The FHIR mapping isn't built yet.

```mermaid
erDiagram
    member ||--o{ coverage : has
    member ||--o{ prior_authorization : requests
    coverage ||--o{ prior_authorization : "is billed to"
    prior_authorization ||--|| decision : "is decided by"
    prior_authorization ||--|| eligibility_request : "is checked by"
    eligibility_request ||--|| eligibility_response : "is answered by"
```

- **`member_id` is on every table.** It is the Kinesis partition key, which keeps one member's changes in order.
- **Audit columns** on every table: `tenant_id`, `tracer_id`, `source_system`, `created_ts`, `updated_ts`. `tracer_id` identifies a record across the pipeline.

## What the data looks like

- **Services:** inpatient, nursing, hospice and home health stays, outpatient services that usually need authorization, and medical equipment.
- **Deadlines:** 72 hours for expedited requests and 7 days for standard ones. About 3% of decisions are late on purpose.
- **Decisions:** 279 approved, 35 denied, 17 partial, 15 withdrawn and 8 pended. Requests from the last 45 days are still pended.
- **Eligibility:** checked minutes after each request arrives. Every member is covered on the service date.
- **Provider numbers (NPIs)** are invented. They start with 9, which no real one does.

`data/mock/exceptions.csv` lists the 40 records that couldn't be fully mapped, such as diagnoses with no ICD-10 code. `data/mock/demo_authorization.json` describes one pended request, UM260000349, to use as an example.

## Sample changes

[sql/03_sample_changes.sql](../sql/03_sample_changes.sql) follows one new request, UM260000355, through the pipeline. Each step is one transaction:

| Step | What happens | Changes |
| --- | --- | --- |
| 1 | A provider submits a request | 2 inserts |
| 2 | Eligibility is checked | 2 inserts |
| 3 | The request is approved | 2 updates |
| 4 | The request is removed | 4 deletes |

```bash
scripts/with_rds.sh psql -v ON_ERROR_STOP=1 -f sql/03_sample_changes.sql
```

To watch each change arrive, run the steps one at a time. After step 4 the tables are back where they started, so you can run the file again.

### CDC test

[sql/04_cdc_test.sql](../sql/04_cdc_test.sql) changes only the tables that [DTA converts today](dta_profile.md), so every step has a result to check in HealthLake. The file says what to expect after each one.

| Step | What happens | Changes |
| --- | --- | --- |
| 1 | A member moves | 1 update |
| 2 | The member gets a second plan | 1 insert |
| 3 | That plan ends | 1 update |
| 4 | An eligibility check is opened, then cancelled | 2 inserts, 1 update |
| 5 | The new rows are removed | 3 deletes |
| 6 | The member changes five times in a row | 5 updates |
| 7 | The member's original row is restored | 1 update |

Load the baseline into HealthLake before step 1. If you stop halfway, run steps 5 and 7 before starting again.
