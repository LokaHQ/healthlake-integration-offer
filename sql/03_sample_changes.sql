-- Sample changes to push through the pipeline: a new prior authorization, from request to deletion.
-- Load the baseline first (scripts/load_postgres.sh). Run one step at a time to follow it, or the
-- whole file at once. Step 4 returns the tables to the baseline, so the file can be run again.
--
-- Synthetic case, no real person: member M278828643 needs a CPAP device (HCPCS E0601) for
-- obstructive sleep apnea (G47.33). Ids are fixed so the records are easy to find in HealthLake.

SET search_path TO prior_auth;

-- Step 1. A provider submits a request, and intake opens it pending review.
-- Two inserts in one transaction.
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
  '26585ef3-c222-5f99-a15e-02b83710c948', 'UM260000355', '17446606-ad2e-05c3-73ad-67cfd9fee93d',
  'dfbccad9-a4f3-5251-925e-953561f094b9', 'a735bf55-83e9-331a-899d-a82a60b9f60c',
  'DME', 'PROSPECTIVE', 'STANDARD',
  '3168c770-abfe-38e7-88e0-03835837c394', '9277653892', 'Darnell Leannon',
  'a5577e5c-b886-37a0-8eee-8ff6feb7ea6b', '9572574751', 'MOUNT AUBURN HOSPITAL',
  'DME', '18', 'HCPCS', 'E0601', 'CPAP device', 'Continuous positive airway pressure device, 3-month rental trial',
  'UNITS', 3, 900.00, current_date + 3, current_date + 93,
  '78275009', 'Obstructive sleep apnea syndrome (disorder)', 'G47.33',
  now(), now() + interval '7 days', 'OPEN',
  'tenant-demo-01', '2981962b-3117-5211-98e2-a761927682d2', 'SAMPLE_CHANGE', now(), now());
INSERT INTO decision (
  decision_id, authorization_id, member_id, determination, x12_action_code, approved_units,
  approved_from_date, approved_to_date, denial_reason_code, denial_reason_desc,
  reviewer_role, reviewer_name, peer_to_peer, decision_ts,
  tenant_id, tracer_id, source_system, created_ts, updated_ts)
VALUES (
  '74f1fc56-190a-5e82-b29d-75b03f141da5', '26585ef3-c222-5f99-a15e-02b83710c948',
  '17446606-ad2e-05c3-73ad-67cfd9fee93d', 'PENDED', 'A4', NULL,
  NULL, NULL, NULL, NULL,
  'UM_NURSE', 'Priya Raman, RN', false, NULL,
  'tenant-demo-01', 'a18a11df-a433-5a15-8728-82988a2c579f', 'SAMPLE_CHANGE', now(), now());
COMMIT;

-- Step 2. Intake checks eligibility with the plan: coverage in force, prior authorization required.
-- Two inserts in one transaction.
BEGIN;
INSERT INTO eligibility_request (
  eligibility_request_id, authorization_id, member_id, coverage_id, payer_id, purpose, request_status,
  requesting_provider_id, requesting_provider_npi, x12_service_type, service_code_system, service_code,
  primary_dx_icd10, serviced_date, requested_ts,
  tenant_id, tracer_id, source_system, created_ts, updated_ts)
VALUES (
  '7d93e127-e922-5226-9b6e-4e67dda79c09', '26585ef3-c222-5f99-a15e-02b83710c948',
  '17446606-ad2e-05c3-73ad-67cfd9fee93d', 'dfbccad9-a4f3-5251-925e-953561f094b9',
  'a735bf55-83e9-331a-899d-a82a60b9f60c', 'AUTH_REQUIREMENTS', 'ACTIVE',
  '3168c770-abfe-38e7-88e0-03835837c394', '9277653892', '18', 'HCPCS', 'E0601',
  'G47.33', current_date + 3, now(),
  'tenant-demo-01', '450e7c75-3d31-5820-bd3e-5ffe80d4683f', 'SAMPLE_CHANGE', now(), now());
INSERT INTO eligibility_response (
  eligibility_response_id, eligibility_request_id, member_id, coverage_id, outcome, disposition, inforce,
  benefit_start, benefit_end, authorization_required, responded_ts,
  tenant_id, tracer_id, source_system, created_ts, updated_ts)
VALUES (
  '80cfaa21-157e-51cc-be11-278e6179cbda', '7d93e127-e922-5226-9b6e-4e67dda79c09',
  '17446606-ad2e-05c3-73ad-67cfd9fee93d', 'dfbccad9-a4f3-5251-925e-953561f094b9', 'COMPLETE',
  'Coverage in force; prior authorization required', true,
  '2026-07-30', NULL, true, now(),
  'tenant-demo-01', 'bc6197df-90fa-56d1-98ad-c2a9fedee3af', 'SAMPLE_CHANGE', now(), now());
COMMIT;

-- Step 3. The payer decides. The nurse reviewer finds the criteria met (sleep test result, symptoms) and
-- approves the 3-month trial. Two updates in one transaction.
BEGIN;
UPDATE decision
   SET determination = 'APPROVED', x12_action_code = 'A1', approved_units = 3,
       approved_from_date = current_date + 3, approved_to_date = current_date + 93,
       reviewer_role = 'UM_NURSE', reviewer_name = 'Priya Raman, RN',
       decision_ts = now(), updated_ts = now()
 WHERE decision_id = '74f1fc56-190a-5e82-b29d-75b03f141da5';
UPDATE prior_authorization
   SET request_status = 'CLOSED', updated_ts = now()
 WHERE authorization_id = '26585ef3-c222-5f99-a15e-02b83710c948';
COMMIT;

-- Step 4. The request is removed: four deletes in one transaction, children first.
BEGIN;
DELETE FROM eligibility_response WHERE eligibility_response_id = '80cfaa21-157e-51cc-be11-278e6179cbda';
DELETE FROM eligibility_request  WHERE eligibility_request_id  = '7d93e127-e922-5226-9b6e-4e67dda79c09';
DELETE FROM decision             WHERE decision_id             = '74f1fc56-190a-5e82-b29d-75b03f141da5';
DELETE FROM prior_authorization  WHERE authorization_id        = '26585ef3-c222-5f99-a15e-02b83710c948';
COMMIT;
