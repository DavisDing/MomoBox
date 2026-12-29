BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('momobox:postgres:migrations', 0));
SET LOCAL search_path = public;

-- The device FK is MATCH FULL. Track the family of a setup session separately.
ALTER TABLE refresh_tokens ADD COLUMN session_family_id UUID;

-- An unbound token has no authoritative historical family. Retire sessions
-- predating a recorded removal or still pointing to an inactive membership.
UPDATE refresh_tokens rt SET revoked_at = CURRENT_TIMESTAMP
FROM users u
WHERE u.id = rt.user_id AND rt.revoked_at IS NULL AND EXISTS (
    SELECT 1 FROM family_members m
    WHERE m.user_id = rt.user_id AND m.deleted_at IS NOT NULL
      AND (m.family_id = rt.family_id OR
           (rt.family_id IS NULL AND (rt.created_at <= m.deleted_at OR u.current_family_id = m.family_id)))
);
UPDATE refresh_tokens rt SET session_family_id = COALESCE(rt.family_id, u.current_family_id)
FROM users u WHERE u.id = rt.user_id AND rt.revoked_at IS NULL;

CREATE OR REPLACE FUNCTION revoke_removed_member_sessions() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF OLD.deleted_at IS NOT NULL OR NEW.deleted_at IS NULL THEN
            RETURN NEW;
        END IF;
    END IF;
    -- Same account lock as creation, rotation and logout. The UPDATE takes
    -- a fresh READ COMMITTED snapshot after any in-flight rotation finishes.
    PERFORM id FROM users WHERE id = OLD.user_id FOR UPDATE;
    UPDATE refresh_tokens SET revoked_at = CURRENT_TIMESTAMP
    WHERE user_id = OLD.user_id AND revoked_at IS NULL
      AND (session_family_id = OLD.family_id OR session_family_id IS NULL);
    RETURN NULL;
END;
$$;

CREATE TABLE api_rate_windows (
    bucket BYTEA PRIMARY KEY CHECK (octet_length(bucket) = 32),
    expires_at TIMESTAMPTZ NOT NULL,
    hits INTEGER NOT NULL CHECK (hits > 0)
);
CREATE INDEX api_rate_windows_expiry ON api_rate_windows (expires_at);

COMMIT;
