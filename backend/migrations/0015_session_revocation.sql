BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('momobox:postgres:migrations', 0));
SET LOCAL search_path = public;

-- Backfill once, preserving every token hash and expiry. Rotation copies
-- this identity to the successor and revokes its predecessor atomically.
ALTER TABLE refresh_tokens ADD COLUMN session_id UUID;
UPDATE refresh_tokens SET session_id = id;
ALTER TABLE refresh_tokens ALTER COLUMN session_id SET NOT NULL;
CREATE INDEX refresh_tokens_active_session ON refresh_tokens (session_id, user_id)
    WHERE revoked_at IS NULL;

CREATE FUNCTION revoke_removed_member_sessions() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF OLD.deleted_at IS NOT NULL OR NEW.deleted_at IS NULL THEN
            RETURN NEW;
        END IF;
    END IF;
    UPDATE refresh_tokens SET revoked_at = CURRENT_TIMESTAMP
    WHERE user_id = OLD.user_id AND revoked_at IS NULL
      AND (family_id = OLD.family_id OR family_id IS NULL);
    RETURN NULL;
END;
$$;

CREATE TRIGGER revoke_removed_member_sessions
AFTER UPDATE OF deleted_at OR DELETE ON family_members
FOR EACH ROW EXECUTE FUNCTION revoke_removed_member_sessions();

COMMIT;
