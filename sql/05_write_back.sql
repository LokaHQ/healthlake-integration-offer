-- The database user of the write-back (src/write_back.py), with only the access it needs.
-- It signs in with an IAM token, so it has no password. Safe to run again.
-- load_postgres.sh runs this, because recreating the schema removes the grants.
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'write_back') THEN
    CREATE ROLE write_back LOGIN;
  END IF;
END $$;
GRANT rds_iam TO write_back;

GRANT USAGE ON SCHEMA prior_auth TO write_back;
GRANT SELECT (coverage_id, member_id, payer_id, tenant_id) ON prior_auth.coverage TO write_back;
GRANT SELECT, INSERT, UPDATE ON prior_auth.prior_authorization TO write_back;
