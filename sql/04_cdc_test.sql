-- CDC test: changes to the tables that DTA converts today, to follow from PostgreSQL to HealthLake.
-- Load the baseline first (scripts/load_postgres.sh), and load it into HealthLake too, so that
-- step 1 updates an existing Patient.
--
-- Run one step at a time and check HealthLake after each. Steps 5 and 7 return the tables to the
-- baseline, so the test can be run again. If you stop halfway, run steps 5 and 7 before restarting.
--
-- Synthetic data, no real person. Fixed ids:
--   Patient                     17446606-ad2e-05c3-73ad-67cfd9fee93d   member M278828643
--   Coverage                    b3b875f1-3d6b-5470-b595-1cce52d24f4c   new
--   CoverageEligibilityRequest  871c7aeb-96f8-5a3d-8836-c621bacd0e91   new

SET search_path TO prior_auth;

-- Step 1. The member moves.
-- Expect: a new version of the Patient with the new address, and still only one Patient.
BEGIN;
UPDATE member
   SET address_line = '12 Harbor Street', city = 'Salem', zip = '01970', county = 'Essex County',
       updated_ts = now()
 WHERE member_id = '17446606-ad2e-05c3-73ad-67cfd9fee93d';
COMMIT;

-- Step 2. The member gets a second plan.
-- Expect: a new active Coverage that points to the Patient and to the existing payer, Aetna.
BEGIN;
INSERT INTO coverage (
  coverage_id, member_id, payer_id, payer_name, line_of_business,
  subscriber_id, subscriber_relationship, policy_holder_name,
  coverage_start, coverage_end, coverage_status,
  tenant_id, tracer_id, source_system, created_ts, updated_ts)
VALUES (
  'b3b875f1-3d6b-5470-b595-1cce52d24f4c', '17446606-ad2e-05c3-73ad-67cfd9fee93d',
  '0133f751-9229-3cfd-815f-b6d4979bdd6a', 'Aetna', 'COMMERCIAL',
  '25d19833-9338-5ad4-8879-952fbd6b89be', 'SELF', 'Damien Mayert',
  current_date - 30, NULL, 'ACTIVE',
  'tenant-demo-01', '65392202-8c27-5d97-b98e-793de1bef3c4', 'SAMPLE_CHANGE', now(), now());
COMMIT;

-- Step 3. That plan ends.
-- Expect: the Coverage has status cancelled and period.end set to today.
BEGIN;
UPDATE coverage
   SET coverage_status = 'TERMED', coverage_end = current_date, updated_ts = now()
 WHERE coverage_id = 'b3b875f1-3d6b-5470-b595-1cce52d24f4c';
COMMIT;

-- Step 4. An eligibility check is opened and cancelled straight away, in two transactions.
-- Each authorization has exactly one check, so the first transaction also adds an authorization.
-- Expect: a CoverageEligibilityRequest with status cancelled, never left active. The authorization
-- repeats an existing provider and facility, so no new Practitioner or Organization appears.
BEGIN;
INSERT INTO prior_authorization (
  authorization_id, auth_number, member_id, coverage_id, payer_id,
  request_type, review_type, priority,
  requesting_provider_id, requesting_provider_npi, requesting_provider_name,
  servicing_facility_id, servicing_facility_npi, servicing_facility_name,
  service_category, x12_service_type, service_code_system, service_code, service_display, service_description,
  unit_type, requested_units, submitted_amount, service_from_date, service_to_date,
  primary_dx_code, primary_dx_desc, primary_dx_icd10,
  received_ts, due_ts, request_status,
  tenant_id, tracer_id, source_system, created_ts, updated_ts)
VALUES (
  'ca147f24-7a38-5d57-b105-9b5ed0232432', 'UM269000001', '17446606-ad2e-05c3-73ad-67cfd9fee93d',
  'dfbccad9-a4f3-5251-925e-953561f094b9', 'a735bf55-83e9-331a-899d-a82a60b9f60c',
  'DME', 'PROSPECTIVE', 'STANDARD',
  '23ea9676-32da-31f2-8bd6-754e1450fc4f', '9651445055', 'Elizbeth Dickinson',
  '2ca615f3-87f7-3283-a447-d919a883b676', '9181553139', 'HANOVER FAMILY HEALTH & URGENT CARE PC',
  'DME', '18', 'HCPCS', 'E0601', 'CPAP device', 'Continuous positive airway pressure device, 3-month rental trial',
  'UNITS', 3, 900.00, current_date + 3, current_date + 93,
  '78275009', 'Obstructive sleep apnea syndrome (disorder)', 'G47.33',
  now(), now() + interval '7 days', 'OPEN',
  'tenant-demo-01', '75ddeac8-724f-5398-b306-e516074254da', 'SAMPLE_CHANGE', now(), now());
INSERT INTO eligibility_request (
  eligibility_request_id, authorization_id, member_id, coverage_id, payer_id, purpose, request_status,
  requesting_provider_id, requesting_provider_npi, x12_service_type, service_code_system, service_code,
  primary_dx_icd10, serviced_date, requested_ts,
  tenant_id, tracer_id, source_system, created_ts, updated_ts)
VALUES (
  '871c7aeb-96f8-5a3d-8836-c621bacd0e91', 'ca147f24-7a38-5d57-b105-9b5ed0232432',
  '17446606-ad2e-05c3-73ad-67cfd9fee93d', 'dfbccad9-a4f3-5251-925e-953561f094b9',
  'a735bf55-83e9-331a-899d-a82a60b9f60c', 'AUTH_REQUIREMENTS', 'ACTIVE',
  '23ea9676-32da-31f2-8bd6-754e1450fc4f', '9651445055', '18', 'HCPCS', 'E0601',
  'G47.33', current_date + 3, now(),
  'tenant-demo-01', 'cf4d07c7-31bc-50ae-9447-cd9b1c3ff530', 'SAMPLE_CHANGE', now(), now());
COMMIT;
BEGIN;
UPDATE eligibility_request
   SET request_status = 'CANCELLED', updated_ts = now()
 WHERE eligibility_request_id = '871c7aeb-96f8-5a3d-8836-c621bacd0e91';
COMMIT;

-- Step 5. The new rows are removed: three deletes in one transaction, children first.
-- Expect: reading the Coverage and the CoverageEligibilityRequest returns 410 Gone. The payers,
-- Practitioner and facility remain, because other rows still use them.
BEGIN;
DELETE FROM eligibility_request WHERE eligibility_request_id = '871c7aeb-96f8-5a3d-8836-c621bacd0e91';
DELETE FROM prior_authorization WHERE authorization_id       = 'ca147f24-7a38-5d57-b105-9b5ed0232432';
DELETE FROM coverage            WHERE coverage_id            = 'b3b875f1-3d6b-5470-b595-1cce52d24f4c';
COMMIT;

-- Step 6. Five quick changes to the same member, each in its own transaction.
-- Expect: the Patient ends with address line '5 Burst Road'. Fewer than five new versions is fine,
-- because a batch only needs the latest row.
BEGIN; UPDATE member SET address_line = '1 Burst Road', updated_ts = now() WHERE member_id = '17446606-ad2e-05c3-73ad-67cfd9fee93d'; COMMIT;
BEGIN; UPDATE member SET address_line = '2 Burst Road', updated_ts = now() WHERE member_id = '17446606-ad2e-05c3-73ad-67cfd9fee93d'; COMMIT;
BEGIN; UPDATE member SET address_line = '3 Burst Road', updated_ts = now() WHERE member_id = '17446606-ad2e-05c3-73ad-67cfd9fee93d'; COMMIT;
BEGIN; UPDATE member SET address_line = '4 Burst Road', updated_ts = now() WHERE member_id = '17446606-ad2e-05c3-73ad-67cfd9fee93d'; COMMIT;
BEGIN; UPDATE member SET address_line = '5 Burst Road', updated_ts = now() WHERE member_id = '17446606-ad2e-05c3-73ad-67cfd9fee93d'; COMMIT;

-- Step 7. The member's original row is restored.
-- Expect: the Patient has the baseline address again. This update carries an old updated_ts, so
-- replay protection must compare commit positions, not updated_ts.
BEGIN;
UPDATE member
   SET address_line = '737 Crona Wall Suite 71', city = 'Waltham', zip = '02453', county = 'Middlesex County',
       updated_ts = '2026-12-08T00:00:00Z'
 WHERE member_id = '17446606-ad2e-05c3-73ad-67cfd9fee93d';
COMMIT;
