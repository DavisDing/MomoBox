BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('momobox:postgres:migrations', 0));
SET LOCAL search_path = public;

CREATE TABLE ha_door_notification_claims (
    family_id UUID NOT NULL,
    integration_id UUID NOT NULL,
    entity_id TEXT NOT NULL,
    occurred_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (integration_id, entity_id, occurred_at),
    FOREIGN KEY (integration_id, family_id)
        REFERENCES ha_integrations (id, family_id) ON DELETE CASCADE
);

CREATE TABLE ha_observation_rules (
    family_id UUID NOT NULL,
    entity_id UUID NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('activity','cycle')),
    start_state TEXT NOT NULL,
    end_state TEXT NOT NULL,
    cycle_limit INTEGER NOT NULL CHECK (cycle_limit BETWEEN 0 AND 100000),
    day_limit INTEGER NOT NULL CHECK (day_limit BETWEEN 0 AND 3660),
    recorded_from TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    maintained_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (family_id,entity_id),
    FOREIGN KEY (entity_id,family_id) REFERENCES ha_entities(id,family_id) ON DELETE CASCADE,
    CHECK (start_state <> end_state)
);

CREATE TABLE ha_maintenance_receipts (
    family_id UUID NOT NULL,
    entity_id UUID NOT NULL,
    id UUID NOT NULL,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (family_id,entity_id,id),
    FOREIGN KEY (entity_id,family_id) REFERENCES ha_entities(id,family_id) ON DELETE CASCADE
);

CREATE TABLE ha_observations (
    family_id UUID NOT NULL,
    entity_id UUID NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('door','activity','cycle','maintenance')),
    occurred_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (family_id,entity_id,kind,occurred_at),
    FOREIGN KEY (entity_id,family_id) REFERENCES ha_entities(id,family_id) ON DELETE CASCADE
);
CREATE INDEX ha_observations_cycles ON ha_observations(family_id,entity_id,occurred_at) WHERE kind='cycle';
CREATE INDEX ha_observations_recent ON ha_observations(family_id,occurred_at DESC);

COMMIT;
