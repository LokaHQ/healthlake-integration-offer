# DTA profile

How the source tables become FHIR R4. The mapping is [dta/profile/mapping-config.yaml](../dta/profile/mapping-config.yaml), a CSV profile for the HealthLake Data Transformation Agent (DTA).

## What it converts

| Table | FHIR resources | Resource id |
| --- | --- | --- |
| `member` | Patient | `member_id` |
| `coverage` | Coverage, payer Organization | `coverage_id`, `payer_id` |
| `prior_authorization` | Practitioner, facility Organization | `requesting_provider_id`, `servicing_facility_id` |
| `eligibility_request` | CoverageEligibilityRequest | `eligibility_request_id` |

- Ids come from the source keys and references are literal, so streamed updates replace what the bulk load created.
- Many rows repeat the same payer, provider or facility, so the output repeats those resources. Remove duplicates before writing a batch to HealthLake.
- ZIP code `00000`, Synthea's placeholder, is left out.

## Not converted yet

| Tables | FHIR resource |
| --- | --- |
| `prior_authorization` with `decision` | ExplanationOfBenefit (Da Vinci PDex prior authorization) |
| `eligibility_response` with `eligibility_request` | CoverageEligibilityResponse |

Both need values from two tables inside one array entry, which DTA can't produce. Joining the columns before calling DTA works: [dta/later/joined-mapping.yaml](../dta/later/joined-mapping.yaml) is tested and lists the columns it expects.

## Change the mapping

You need `dta.py` from the HealthLake DTA skill, which isn't in this repository. It calls APIs that the AWS CLI doesn't cover. Set `AWS_PROFILE` and `AWS_REGION`, and run from the repository root.

1. Build a sample small enough for one `TransformData` call. It covers every coded value:

   ```bash
   uv run src/sample_mock.py
   mkdir -p data/preview
   cp data/sample/{member,coverage,prior_authorization,eligibility_request}.csv data/preview/
   ```

2. Edit the mapping, check it, and upload it to the profile's draft:

   ```bash
   dta.py lint-csv --mapping dta/profile/mapping-config.yaml --csv-dir data/preview
   dta.py push --profile-id <profile-id> --dir dta/profile
   ```

3. Convert the sample and read the output, not only the coverage figures:

   ```bash
   dta.py transform --profile-id <profile-id> --csv data/preview --no-provenance --out out/preview
   ```

4. Publish. `TransformData` uses the draft, but bulk jobs use the latest published version:

   ```bash
   aws healthlake publish-data-transformation-profile --profile-id <profile-id> --source-format CSV
   ```

To create the profile in another account, run `scripts/create_dta_profile.sh`. It needs only the AWS CLI, and it publishes the first version.

[dta/agent_instructions.md](../dta/agent_instructions.md) is the brief that the DTA agent wrote the first draft from. The mapping was then corrected by hand, so edit the mapping rather than running the agent again.

## Lessons for the mapping

- Declare each table once and list all its resources under it. Otherwise the drift report shows mapped columns as unmapped.
- Indexes such as `item[0]` work only in `fieldMappings`. In child tables DTA writes them as literal field names, which is invalid FHIR.
- For an array inside a child table, build it as text and set `targetFhirType: json`.
- A code system needs the same condition as its code, or empty codes leave a system behind.
