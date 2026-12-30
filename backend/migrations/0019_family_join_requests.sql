BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('momobox:postgres:migrations', 0));
SET LOCAL search_path = public;

-- Pending applicants have an account but no membership, current family, or
-- device scope. Retain each decision separately when an applicant retries.
CREATE TABLE family_join_requests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    family_id UUID NOT NULL REFERENCES families(id) ON DELETE RESTRICT,
    applicant_id UUID NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
    invite_id UUID NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    reviewed_at TIMESTAMPTZ,
    reviewed_by UUID,
    FOREIGN KEY (invite_id, family_id) REFERENCES family_invites(id, family_id) ON DELETE RESTRICT,
    FOREIGN KEY (family_id, reviewed_by) REFERENCES family_members(family_id, user_id) ON DELETE RESTRICT,
    CHECK (reviewed_by IS DISTINCT FROM applicant_id),
    CHECK ((status = 'pending' AND reviewed_at IS NULL AND reviewed_by IS NULL) OR
           (status <> 'pending' AND reviewed_at IS NOT NULL AND reviewed_by IS NOT NULL))
);

CREATE UNIQUE INDEX family_join_pending_applicant
    ON family_join_requests (applicant_id) WHERE status = 'pending';
CREATE INDEX family_join_review_queue
    ON family_join_requests (family_id, created_at, id) WHERE status = 'pending';
CREATE INDEX family_join_latest
    ON family_join_requests (applicant_id, created_at DESC, id DESC);

COMMIT;
