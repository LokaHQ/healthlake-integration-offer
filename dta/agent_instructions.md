Generate the mapping that converts these six prior authorization tables to FHIR R4. All data is synthetic. Use sourceSystemId prior-auth. BASE below means https://fhir.loka.com/healthlake-cdc.

RULES FOR EVERY RESOURCE
- Map id directly from the source key named below. Do not rely on generated ids.
- Never use resourceReference. Write references as literals with an expression inside a conditional on that column, for example Patient/${member_id}.
- meta.tag[0]: system BASE/tenant-id, code tenant_id. meta.tag[1]: system BASE/tracer-id, code tracer_id.
- Timestamps are already valid FHIR (2026-12-08T00:00:00Z) and dates are yyyy-MM-dd: map them direct. An empty column means the field is absent. Where a coded field is absent, leave out its system too.
- Do not add settings that are not in the documented CSV mapping schema.

member -> Patient, id member_id, profile http://hl7.org/fhir/us/core/StructureDefinition/us-core-patient
- identifier: type http://terminology.hl7.org/CodeSystem/v2-0203 code MB, system BASE/member-number, value member_number.
- name: family last_name, given first_name then middle_name (may be empty). gender: M=male, F=female. birthDate. deceasedDateTime from death_date.
- address: line address_line, city, district county, state as the two-letter USPS code (Massachusetts=MA), postalCode zip, country US.
- communication language: system urn:ietf:bcp:47, code preferred_language.
- US Core race extension, OMB system urn:oid:2.16.840.1.113883.6.238: white=2106-3 White, black=2054-5 Black or African American, asian=2028-9 Asian, native=1002-5 American Indian or Alaska Native, hawaiian=2076-8 Native Hawaiian or Other Pacific Islander. For other, send only the required text, Other Race, with no ombCategory.
- US Core ethnicity extension, same system: hispanic=2135-2 Hispanic or Latino, nonhispanic=2186-5 Not Hispanic or Latino.

coverage -> Coverage, id coverage_id, profile http://hl7.org/fhir/us/core/StructureDefinition/us-core-coverage
- status from coverage_status: ACTIVE=active, TERMED=cancelled. subscriberId subscriber_id. identifier: type code MB as above, system BASE/subscriber-id, value subscriber_id. beneficiary Patient/${member_id}. payor Organization/${payer_id}. period coverage_start to coverage_end.
- type, system urn:oid:2.16.840.1.113883.3.221.5: MEDICARE=1, MEDICAID=2, DUAL=14, COMMERCIAL=5.
- relationship, system http://terminology.hl7.org/CodeSystem/subscriber-relationship: SELF=self, SPOUSE=spouse, CHILD=child, OTHER=other.
- class: type http://terminology.hl7.org/CodeSystem/coverage-class code plan, value line_of_business, name payer_name.
coverage also -> payer Organization, id payer_id, name payer_name, active true, type http://terminology.hl7.org/CodeSystem/organization-type code pay, identifier BASE/payer-id. Many rows share a payer. No tracer tag.

prior_authorization with decision -> one ExplanationOfBenefit per authorization, id authorization_id, profile http://hl7.org/fhir/us/davinci-pdex/StructureDefinition/pdex-priorauthorization. decision is one-to-one: join decision.authorization_id to prior_authorization. Do not produce a separate resource for decision.
- identifier BASE/auth-number and preAuthRef: auth_number. use preauthorization. patient, created received_ts, insurer Organization/${payer_id}, provider Practitioner/${requesting_provider_id}, insurance focal true with Coverage/${coverage_id}.
- type, system http://terminology.hl7.org/CodeSystem/claim-type: INPATIENT and POST_ACUTE=institutional, OUTPATIENT and DME=professional.
- priority, system http://terminology.hl7.org/CodeSystem/processpriority: EXPEDITED=stat, STANDARD=normal.
- diagnosis, sequence 1, type http://terminology.hl7.org/CodeSystem/ex-diagnosistype code principal, text primary_dx_desc. Coding: ICD-10-CM (http://hl7.org/fhir/sid/icd-10-cm) from primary_dx_icd10, and SNOMED CT (http://snomed.info/sct) from primary_dx_code. Either can be empty; with both empty there is no diagnosis.
- item, sequence 1: category https://x12.org/codes/service-type-codes from x12_service_type; productOrService code service_code with system CPT=http://www.ama-assn.org/go/cpt, HCPCS=https://www.cms.gov/Medicare/Coding/HCPCSReleaseCodeSets, text service_display and no coding display; servicedPeriod; quantity requested_units (a number) with unit from unit_type in lower case.
- total: category http://hl7.org/fhir/us/davinci-pdex/CodeSystem/PriorAuthorizationValueCodes code submitted, amount submitted_amount (a number) USD.
- From decision.determination: status WITHDRAWN=cancelled, all others active; outcome PENDED=queued, PARTIAL=partial, all others complete; disposition Approved, Partial, Denied, Withdrawn or Pended.
- From decision, in item 1 adjudication: category http://terminology.hl7.org/CodeSystem/adjudication code submitted, with amount submitted_amount USD if it is reachable; reason text denial_reason_desc when present; extension http://hl7.org/fhir/us/davinci-pdex/StructureDefinition/extension-reviewAction containing http://hl7.org/fhir/us/davinci-pdex/StructureDefinition/extension-reviewActionCode, a CodeableConcept with system https://codesystem.x12.org/005010/306 and code x12_action_code; extension http://hl7.org/fhir/us/davinci-pdex/StructureDefinition/base-ext-when-adjudicated, a dateTime from decision_ts when present.
prior_authorization also -> requesting Practitioner, id requesting_provider_id, NPI system http://hl7.org/fhir/sid/us-npi, name from requesting_provider_name (first word given, the rest family); and servicing facility Organization, id servicing_facility_id, NPI, name, type prov.

eligibility_request -> CoverageEligibilityRequest, id eligibility_request_id
- status ACTIVE=active, CANCELLED=cancelled. purpose AUTH_REQUIREMENTS=auth-requirements, BENEFITS=benefits, DISCOVERY=discovery, VALIDATION=validation. patient, servicedDate serviced_date, created requested_ts, provider Practitioner, insurer Organization, insurance focal true with the Coverage, and one item with category, productOrService and diagnosis coded as above.

eligibility_response -> CoverageEligibilityResponse, id eligibility_response_id
- status active, outcome COMPLETE=complete, disposition, patient, created responded_ts, request CoverageEligibilityRequest/${eligibility_request_id}, insurance with the Coverage, inforce (True or False, a boolean), benefitPeriod, and an item with authorizationRequired (a boolean).
- FHIR also requires purpose and insurer. They exist only in eligibility_request, which is one-to-one with this table. If the response cannot read them, build this resource from the eligibility_request table and merge eligibility_response into it.

If the mapping schema cannot express something here, say so and name the field. Do not leave it out silently.
