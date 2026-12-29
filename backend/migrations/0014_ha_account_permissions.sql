BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('momobox:postgres:migrations', 0));
SET LOCAL search_path = public;

-- NULL user_id retains a shared role default. A named account's explicit
-- decision (including deny) takes precedence over that default.
ALTER TABLE ha_entity_permissions
    ADD COLUMN user_id UUID,
    ADD CONSTRAINT ha_permission_member_fk FOREIGN KEY (family_id, user_id)
        REFERENCES family_members (family_id, user_id) ON DELETE CASCADE,
    DROP CONSTRAINT ha_entity_permissions_entity_role_key;

CREATE UNIQUE INDEX ha_permissions_role_default
    ON ha_entity_permissions (entity_id, role) WHERE user_id IS NULL;
CREATE UNIQUE INDEX ha_permissions_account
    ON ha_entity_permissions (entity_id, user_id) WHERE user_id IS NOT NULL;
CREATE INDEX ha_permissions_family_account
    ON ha_entity_permissions (family_id, user_id) WHERE user_id IS NOT NULL AND deleted_at IS NULL;

-- Do not revive an old exception after a member leaves, rejoins or changes role.
CREATE FUNCTION retire_ha_account_permissions() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    UPDATE ha_entity_permissions SET deleted_at = CURRENT_TIMESTAMP, updated_at = CURRENT_TIMESTAMP
    WHERE family_id = OLD.family_id AND user_id = OLD.user_id AND deleted_at IS NULL;
    RETURN NEW;
END;
$$;

CREATE TRIGGER retire_ha_account_permissions
AFTER UPDATE OF role, joined_at, deleted_at ON family_members
FOR EACH ROW WHEN (OLD.role IS DISTINCT FROM NEW.role OR OLD.joined_at IS DISTINCT FROM NEW.joined_at
                   OR OLD.deleted_at IS DISTINCT FROM NEW.deleted_at)
EXECUTE FUNCTION retire_ha_account_permissions();

CREATE VIEW ha_effective_permissions AS
SELECT m.family_id, m.user_id, m.role, p.entity_id, p.can_view, p.can_control, p.allowed_commands,
       p.user_id AS override_user_id
FROM family_members m
JOIN LATERAL (
    SELECT DISTINCT ON (a.entity_id) a.entity_id, a.user_id, a.can_view, a.can_control, a.allowed_commands
    FROM ha_entity_permissions a
    WHERE a.family_id = m.family_id AND a.role = m.role AND a.deleted_at IS NULL
      AND (a.user_id IS NULL OR a.user_id = m.user_id)
    ORDER BY a.entity_id, a.user_id NULLS LAST
) p ON true
WHERE m.deleted_at IS NULL;

COMMIT;
