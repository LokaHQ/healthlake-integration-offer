-- Synthetic prior authorization database.
-- Six tables: member, coverage, prior_authorization, decision, eligibility_request,
-- eligibility_response (FHIR Patient, Coverage, prior auth EOB, CoverageEligibilityRequest/Response).
-- Every table carries the same audit envelope: tenant_id, tracer_id, source_system,
-- created_ts, updated_ts. tracer_id identifies a record across the pipeline.
-- Every table also has member_id: it is the Kinesis partition key, which keeps one member's changes
-- in order. src/build_mock.py reads its column lists from this file.

DROP SCHEMA IF EXISTS prior_auth CASCADE;
CREATE SCHEMA prior_auth;
SET search_path TO prior_auth;

-- Member demographics. Eligibility spans are in coverage.
CREATE TABLE member (
  member_id               uuid PRIMARY KEY,
  member_number           text NOT NULL UNIQUE,
  first_name text, middle_name text, last_name text,
  birth_date date, death_date date, gender text,
  race text, ethnicity text,
  address_line text, city text, state text, zip text, county text,
  preferred_language      text,
  tenant_id text NOT NULL, tracer_id uuid NOT NULL, source_system text NOT NULL,
  created_ts timestamptz NOT NULL, updated_ts timestamptz NOT NULL
);

-- Eligibility span: one member, one payer, one contiguous period (FHIR Coverage).
CREATE TABLE coverage (
  coverage_id             uuid PRIMARY KEY,
  member_id               uuid NOT NULL REFERENCES member,
  payer_id                uuid NOT NULL,
  payer_name              text NOT NULL,
  line_of_business        text NOT NULL,     -- MEDICARE | MEDICAID | DUAL | COMMERCIAL
  subscriber_id           text,
  subscriber_relationship text,              -- SELF | SPOUSE | CHILD | OTHER
  policy_holder_name      text,
  coverage_start date NOT NULL, coverage_end date,   -- end null while active
  coverage_status         text NOT NULL,     -- ACTIVE | TERMED
  tenant_id text NOT NULL, tracer_id uuid NOT NULL, source_system text NOT NULL,
  created_ts timestamptz NOT NULL, updated_ts timestamptz NOT NULL
);

-- Prior authorization request with its single service line and primary diagnosis.
-- coverage_id is the span active when the request was received; payer_id is the insurer.
CREATE TABLE prior_authorization (
  authorization_id         uuid PRIMARY KEY,
  auth_number              text NOT NULL UNIQUE,
  member_id                uuid NOT NULL REFERENCES member,
  coverage_id              uuid NOT NULL REFERENCES coverage,
  payer_id                 uuid NOT NULL,
  request_type             text NOT NULL,    -- INPATIENT | OUTPATIENT | POST_ACUTE | DME
  review_type              text NOT NULL,    -- PROSPECTIVE | CONCURRENT
  priority                 text NOT NULL,    -- STANDARD | EXPEDITED
  requesting_provider_id   uuid,
  requesting_provider_npi  text,
  requesting_provider_name text,
  servicing_facility_id    uuid,
  servicing_facility_npi   text,
  servicing_facility_name  text,
  service_category         text NOT NULL,
  x12_service_type         text NOT NULL,    -- X12 service type code
  service_code_system      text NOT NULL,    -- CPT | HCPCS
  service_code             text NOT NULL,
  service_display          text,
  service_description      text,             -- source (SNOMED) description
  unit_type                text NOT NULL,    -- DAYS | VISITS | UNITS
  requested_units          int  NOT NULL,
  submitted_amount         numeric(12,2),
  service_from_date date NOT NULL, service_to_date date NOT NULL,
  primary_dx_code          text,             -- SNOMED CT (source)
  primary_dx_desc          text,
  primary_dx_icd10         text,             -- null when the crosswalk has no match
  received_ts              timestamptz NOT NULL,
  due_ts                   timestamptz NOT NULL,   -- 72 h expedited, 7 days standard
  request_status           text NOT NULL,    -- OPEN | CLOSED
  tenant_id text NOT NULL, tracer_id uuid NOT NULL, source_system text NOT NULL,
  created_ts timestamptz NOT NULL, updated_ts timestamptz NOT NULL
);

-- Current decision for each authorization. Pended requests have a PENDED (A4) row.
CREATE TABLE decision (
  decision_id         uuid PRIMARY KEY,
  authorization_id    uuid NOT NULL UNIQUE REFERENCES prior_authorization,
  member_id           uuid NOT NULL REFERENCES member,   -- copied from the authorization
  determination       text NOT NULL,         -- APPROVED | PARTIAL | DENIED | WITHDRAWN | PENDED
  x12_action_code     text NOT NULL,         -- A1 | A2 | A3 | C | A4
  approved_units      int,
  approved_from_date date, approved_to_date date,
  denial_reason_code  text, denial_reason_desc text,
  reviewer_role       text,                  -- UM_NURSE | MEDICAL_DIRECTOR
  reviewer_name       text,
  peer_to_peer        boolean NOT NULL,
  decision_ts         timestamptz,           -- null while pended
  tenant_id text NOT NULL, tracer_id uuid NOT NULL, source_system text NOT NULL,
  created_ts timestamptz NOT NULL, updated_ts timestamptz NOT NULL
);

-- Eligibility check made at intake for each authorization (FHIR CoverageEligibilityRequest).
CREATE TABLE eligibility_request (
  eligibility_request_id  uuid PRIMARY KEY,
  authorization_id        uuid NOT NULL UNIQUE REFERENCES prior_authorization,
  member_id               uuid NOT NULL REFERENCES member,
  coverage_id             uuid NOT NULL REFERENCES coverage,
  payer_id                uuid NOT NULL,     -- insurer asked
  purpose                 text NOT NULL,     -- AUTH_REQUIREMENTS | BENEFITS | DISCOVERY | VALIDATION
  request_status          text NOT NULL,     -- ACTIVE | CANCELLED
  requesting_provider_id  uuid,
  requesting_provider_npi text,
  x12_service_type        text,
  service_code_system     text,              -- CPT | HCPCS
  service_code            text,
  primary_dx_icd10        text,
  serviced_date           date,
  requested_ts            timestamptz NOT NULL,
  tenant_id text NOT NULL, tracer_id uuid NOT NULL, source_system text NOT NULL,
  created_ts timestamptz NOT NULL, updated_ts timestamptz NOT NULL
);

-- Payer answer to the eligibility check (FHIR CoverageEligibilityResponse).
CREATE TABLE eligibility_response (
  eligibility_response_id uuid PRIMARY KEY,
  eligibility_request_id  uuid NOT NULL UNIQUE REFERENCES eligibility_request,
  member_id               uuid NOT NULL REFERENCES member,
  coverage_id             uuid NOT NULL REFERENCES coverage,
  outcome                 text NOT NULL,     -- COMPLETE (QUEUED | PARTIAL | ERROR unused in the mock)
  disposition             text,
  inforce                 boolean NOT NULL,  -- coverage in force on the service date
  benefit_start date, benefit_end date,
  authorization_required  boolean NOT NULL,
  responded_ts            timestamptz NOT NULL,
  tenant_id text NOT NULL, tracer_id uuid NOT NULL, source_system text NOT NULL,
  created_ts timestamptz NOT NULL, updated_ts timestamptz NOT NULL
);

CREATE INDEX ON coverage (member_id);
CREATE INDEX ON prior_authorization (member_id);
CREATE INDEX ON prior_authorization (coverage_id);
CREATE INDEX ON decision (member_id);
CREATE INDEX ON eligibility_request (member_id);
CREATE INDEX ON eligibility_request (coverage_id);
CREATE INDEX ON eligibility_response (member_id);
CREATE INDEX ON eligibility_response (coverage_id);
