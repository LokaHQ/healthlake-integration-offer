# Infrastructure

How to deploy the pipeline's AWS resources with Terraform, add new ones, and remove them. The code is in [infra/terraform](../infra/terraform).

**Active now:** the network, the PostgreSQL database, its secret, a bastion to reach it, and the buckets, key and role for DTA. DMS, Kinesis and HealthLake are written but commented out until we need them.

> **Cost:** the active resources cost roughly $0.09 an hour (about $2 a day), even when idle. With DMS, Kinesis and HealthLake on, it is about $0.44 an hour. [Destroy the stack](#destroy) when you don't need it.

## Set up

You need Terraform 1.11 or later, AWS CLI v2 with the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html), and an AWS SSO profile for the sandbox account.

Run every command in this guide from `infra/terraform`.

1. Create your variables file and fill in the account ID and profile:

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

3. See the endpoints and IDs:

   ```bash
   terraform output
   ```

State is stored in a local file, `terraform.tfstate`. Only the person who applied can update or destroy the stack, so don't delete that file while resources exist.

### Reach the database

The database has no public access. `scripts/with_rds.sh` opens a temporary Session Manager tunnel through the bastion, runs one command, and closes the tunnel. It needs `psql` on your machine (on macOS, `brew install libpq` and add it to your `PATH`). From the repository root:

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

### Turn on DMS, Kinesis or HealthLake

These are commented out. Every line of a commented block starts with `# `, so select the block and use your editor's toggle-comment command.

- **DMS and Kinesis:** `dms.tf`, `streaming.tf`, and the commented parts of `network.tf`, `variables.tf` and `outputs.tf`.
- **HealthLake:** `healthlake.tf`, the `awscc` provider in `terraform.tf` and `providers.tf`, and its outputs.

Then run `terraform init`, and plan and apply as above.

The DMS task covers the six tables in [synthetic_data.md](synthetic_data.md) and is created stopped. Load the data before you start it: it streams changes made after it starts, not the rows already there. To replicate other tables, change `cdc_tables` in `variables.tf`.

**Check first:** if your organization's policies block untagged resources, DMS may fail to create its network interface, because AWS creates it without the project tags. Ask the policy's owner for an exception before you deploy DMS.

## Add a new resource

1. **Pick the file** for the part of the pipeline it belongs to. Create a new file for a new part, such as `lambda.tf`.

   | File | Contents |
   | --- | --- |
   | `network.tf` | VPC, subnets, security groups, VPC endpoints (the ones for DMS are commented out) |
   | `bastion.tf` | Private instance used to reach the database, and its role |
   | `database.tf` | PostgreSQL database and its secret |
   | `dms.tf` | DMS roles, instance, endpoints and task (commented out) |
   | `streaming.tf` | Kinesis stream and dead-letter queue (commented out) |
   | `dta.tf` | KMS key, buckets and role for DTA jobs |
   | `healthlake.tf` | FHIR data store (commented out) |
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
- **Providers:** use `aws`. Use `awscc` only when `aws` lacks the resource, as with the HealthLake data store.
- **Secrets:** keep them out of state by using write-only arguments, as in `database.tf`.
- **IAM:** allow only the actions and resources needed.
- **Private network:** there is no internet access from the VPC. Anything inside it that calls an AWS service needs a VPC endpoint; add interface endpoints to the list in `network.tf`.

## Destroy

This permanently deletes the database, the DTA buckets with everything in them, and the FHIR data store if you turned it on:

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
| `Saved plan is stale` | Something changed since the plan was made. Plan again |
