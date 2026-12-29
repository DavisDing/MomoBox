BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('momobox:postgres:migrations', 0));
SET LOCAL search_path = public;

-- Only explicit grants. No household geometry, dashboard JSON or coordinates.
CREATE TABLE ha_floor_access (
    family_id UUID NOT NULL,
    integration_id UUID NOT NULL,
    user_id UUID NOT NULL,
    PRIMARY KEY (integration_id, user_id),
    FOREIGN KEY (integration_id, family_id) REFERENCES ha_integrations(id, family_id) ON DELETE CASCADE,
    FOREIGN KEY (family_id, user_id) REFERENCES family_members(family_id, user_id) ON DELETE CASCADE
);

CREATE FUNCTION retire_ha_floor_access() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    IF TG_TABLE_NAME = 'family_members' THEN
        DELETE FROM ha_floor_access WHERE family_id = OLD.family_id AND user_id = OLD.user_id;
    ELSE
        DELETE FROM ha_floor_access WHERE family_id = OLD.family_id AND integration_id = OLD.id;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER retire_ha_floor_member
AFTER UPDATE OF role, joined_at, deleted_at ON family_members
FOR EACH ROW WHEN (OLD.role IS DISTINCT FROM NEW.role OR OLD.joined_at IS DISTINCT FROM NEW.joined_at
                   OR OLD.deleted_at IS DISTINCT FROM NEW.deleted_at)
EXECUTE FUNCTION retire_ha_floor_access();

CREATE TRIGGER retire_ha_floor_instance
AFTER UPDATE OF base_url, access_token_ciphertext, deleted_at ON ha_integrations
FOR EACH ROW WHEN (OLD.base_url IS DISTINCT FROM NEW.base_url
                   OR OLD.access_token_ciphertext IS DISTINCT FROM NEW.access_token_ciphertext
                   OR OLD.deleted_at IS DISTINCT FROM NEW.deleted_at)
EXECUTE FUNCTION retire_ha_floor_access();
COMMIT;
