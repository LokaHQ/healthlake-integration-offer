-- Prepare the tables for change data capture with AWS DMS.
-- Full row images on update and delete: without them a delete carries only the primary key, so the
-- member_id that partitions the stream would be missing.
ALTER TABLE prior_auth.member               REPLICA IDENTITY FULL;
ALTER TABLE prior_auth.coverage             REPLICA IDENTITY FULL;
ALTER TABLE prior_auth.prior_authorization  REPLICA IDENTITY FULL;
ALTER TABLE prior_auth.decision             REPLICA IDENTITY FULL;
ALTER TABLE prior_auth.eligibility_request  REPLICA IDENTITY FULL;
ALTER TABLE prior_auth.eligibility_response REPLICA IDENTITY FULL;
