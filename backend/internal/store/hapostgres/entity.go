package hapostgres

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/momobox/backend/internal/homeassistant"
)

type EntityRepository struct {
	db DB
}

func NewEntityRepository(db DB) *EntityRepository {
	return &EntityRepository{db: db}
}

var _ homeassistant.EntityRepository = (*EntityRepository)(nil)

type persistedEntityAttributes struct {
	Source         homeassistant.SourceMetadata `json:"source"`
	Layout         homeassistant.DeviceLayout   `json:"layout"`
	HVACModes      []string `json:"hvac_modes,omitempty"`
	FanModes       []string `json:"fan_modes,omitempty"`
	TemperatureMin *float64 `json:"temperature_min,omitempty"`
	TemperatureMax *float64 `json:"temperature_max,omitempty"`
}

func (r *EntityRepository) ReplaceForIntegration(ctx context.Context, familyID, integrationID string, entities []homeassistant.HAEntity) error {
	return r.replace(ctx, familyID, integrationID, nil, entities, nil, "")
}

func (r *EntityRepository) ReplaceDiscovery(ctx context.Context, integration homeassistant.Integration, devices []homeassistant.HADevice, entities []homeassistant.HAEntity, revision string) error {
	return r.replace(ctx, integration.FamilyID, integration.ID, devices, entities, &integration, revision)
}

func (r *EntityRepository) replace(ctx context.Context, familyID, integrationID string, devices []homeassistant.HADevice, entities []homeassistant.HAEntity, expected *homeassistant.Integration, revision string) error {
	if err := requireDB(r.db); err != nil {
		return err
	}
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin Home Assistant entity replacement: %w", err)
	}
	defer rollback(tx)
	// Discovery can overlap. Serialize replacement for this integration, including
	// the absent-row case which cannot be protected by an entity row lock.
	var lockedID string
	err = tx.QueryRowContext(ctx, `SELECT id::text FROM ha_integrations
WHERE id = $1 AND family_id = $2 AND deleted_at IS NULL FOR UPDATE`, integrationID, familyID).Scan(&lockedID)
	if errors.Is(err, sql.ErrNoRows) {
		return notFound("Home Assistant integration", err)
	}
	if err != nil {
		return fmt.Errorf("lock Home Assistant discovery: %w", err)
	}

	if expected != nil {
		var current bool
		if err := tx.QueryRowContext(ctx, `SELECT enabled AND base_url = $2 AND access_token_ciphertext = $3
FROM ha_integrations WHERE id = $1`, integrationID, expected.BaseURL, expected.AccessTokenCiphertext).Scan(&current); err != nil {
			return fmt.Errorf("review Home Assistant discovery connection: %w", err)
		}
		if !current {
			return &homeassistant.BusinessError{Code: homeassistant.CodeInvalidArgument, Message: "connection changed, preview again"}
		}
		oldDevices, err := listDevices(ctx, tx, familyID, integrationID)
		if err != nil {
			return err
		}
		oldEntities, err := listEntities(ctx, tx, familyID, integrationID)
		if err != nil {
			return err
		}
		if revision == "" || homeassistant.DiscoveryPlan(*expected, oldDevices, devices, oldEntities, entities).Revision != revision {
			return &homeassistant.BusinessError{Code: homeassistant.CodeInvalidArgument, Message: "catalog changed, preview again"}
		}
	}
	if devices != nil {
		ids := make([]string, len(devices))
		for i := range devices {
			ids[i] = devices[i].ID
		}
		if err := replaceDevices(ctx, tx, familyID, integrationID, devices); err != nil {
			return err
		}
		stable := make(map[string]string, len(devices))
		for i := range devices {
			stable[ids[i]] = devices[i].ID
		}
		for i := range entities {
			if entities[i].DeviceID != "" {
				id, ok := stable[entities[i].DeviceID]
				if !ok {
					return errors.New("missing device in discovery snapshot")
				}
				entities[i].DeviceID = id
			}
		}
	}
	// Free the partial unique index inside the transaction so two registered
	// entities can exchange addresses. Grants remain keyed by the original row.
	_, err = tx.ExecContext(ctx, `
UPDATE ha_entities SET deleted_at = CURRENT_TIMESTAMP, is_visible = FALSE,
    is_controllable = FALSE, updated_at = CURRENT_TIMESTAMP
WHERE family_id = $1 AND integration_id = $2 AND deleted_at IS NULL`, familyID, integrationID)
	if err != nil {
		return fmt.Errorf("stage Home Assistant discovery: %w", err)
	}
	for _, entity := range entities {
		if err := upsertEntity(ctx, tx, familyID, integrationID, entity); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit Home Assistant entity replacement: %w", err)
	}
	return nil
}

func upsertEntity(ctx context.Context, tx *sql.Tx, familyID, integrationID string, entity homeassistant.HAEntity) error {
	// Never transfer a grant from a different registry entry at the same address.
	if strings.TrimSpace(entity.Source.RegistryID) == "" {
		return errors.New("cannot persist an unregistered Home Assistant entity")
	}
	var existingID string
	var saved []byte
	err := tx.QueryRowContext(ctx, `SELECT id::text, current_attributes
FROM ha_entities WHERE family_id = $1 AND integration_id = $2 AND domain = $3
AND COALESCE(current_attributes #>> '{source,registry_id}', '') = $4
AND COALESCE(current_attributes #>> '{source,platform}', '') = $5
AND COALESCE(current_attributes #>> '{source,config_entry}', '') = $6
AND ha_device_id IS NOT DISTINCT FROM $7::uuid
ORDER BY updated_at DESC, id LIMIT 1 FOR UPDATE`, familyID, integrationID, entity.Domain,
		entity.Source.RegistryID, entity.Source.Platform, entity.Source.ConfigEntry,
		nullableText(entity.DeviceID)).Scan(&existingID, &saved)
	if err == nil {
		var previous persistedEntityAttributes
		if err := json.Unmarshal(saved, &previous); err != nil {
			return fmt.Errorf("read Home Assistant layout: %w", err)
		}
		entity.Layout = previous.Layout
		entity.ID = existingID
	} else if !errors.Is(err, sql.ErrNoRows) {
		return fmt.Errorf("lock Home Assistant entity identity: %w", err)
	}
	if entity.DeviceID != "" {
		var exists bool
		err := tx.QueryRowContext(ctx, `
SELECT EXISTS (
    SELECT 1
    FROM ha_devices
    WHERE id = $1 AND family_id = $2 AND integration_id = $3 AND deleted_at IS NULL
)`, entity.DeviceID, familyID, integrationID).Scan(&exists)
		if err != nil {
			return fmt.Errorf("validate Home Assistant entity device: %w", err)
		}
		if !exists {
			return notFound("Home Assistant device", sql.ErrNoRows)
		}
	}
	if entity.Capabilities == nil {
		entity.Capabilities = []string{}
	}
	capabilities, err := marshalJSON(entity.Capabilities)
	if err != nil {
		return err
	}
	attributes, err := marshalJSON(persistedEntityAttributes{
		Source:         entity.Source,
		Layout:         entity.Layout,
		HVACModes:      entity.HVACModes,
		FanModes:       entity.FanModes,
		TemperatureMin: entity.TemperatureMin,
		TemperatureMax: entity.TemperatureMax,
	})
	if err != nil {
		return err
	}
	// A primary-key collision alone is never proof of a source match.
	result, err := tx.ExecContext(ctx, `
INSERT INTO ha_entities (
    id, family_id, integration_id, ha_device_id, entity_id, domain, name,
    area_name, capabilities, current_state, current_attributes, is_visible,
    is_controllable, last_state_at, created_at, updated_at, deleted_at
) VALUES (
    $1, $2, $3, $4, $5, $6, $7,
    $8, $9::jsonb, $10, $11::jsonb, $12,
    $13, $14, $15, $16, NULL
)
ON CONFLICT (id)
DO UPDATE SET
    entity_id = EXCLUDED.entity_id,
    ha_device_id = EXCLUDED.ha_device_id,
    domain = EXCLUDED.domain,
    name = EXCLUDED.name,
    area_name = EXCLUDED.area_name,
    capabilities = EXCLUDED.capabilities,
    current_state = EXCLUDED.current_state,
    current_attributes = EXCLUDED.current_attributes,
    is_visible = EXCLUDED.is_visible,
    is_controllable = EXCLUDED.is_controllable,
    last_state_at = EXCLUDED.last_state_at,
    updated_at = clock_timestamp(),
    deleted_at = NULL
WHERE ha_entities.family_id = EXCLUDED.family_id
  AND ha_entities.integration_id = EXCLUDED.integration_id
  AND ha_entities.domain = EXCLUDED.domain
  AND ha_entities.id = $17::uuid`,
		entity.ID,
		familyID,
		integrationID,
		nullableText(entity.DeviceID),
		entity.EntityID,
		entity.Domain,
		entity.Name,
		nullableText(entity.AreaName),
		capabilities,
		nullableText(entity.CurrentState),
		attributes,
		entity.IsVisible,
		entity.IsControllable,
		entity.LastStateAt,
		entity.CreatedAt,
		entity.UpdatedAt,
		nullableText(existingID),
	)
	if err != nil {
		return fmt.Errorf("upsert Home Assistant entity: %w", err)
	}
	return requireAffected(result, "Home Assistant entity identity")
}

func (r *EntityRepository) Get(ctx context.Context, familyID, integrationID, entityID string) (homeassistant.HAEntity, error) {
	if err := requireDB(r.db); err != nil {
		return homeassistant.HAEntity{}, err
	}
	entity, err := scanEntity(r.db.QueryRowContext(ctx, entitySelect+`
WHERE family_id = $1
  AND integration_id = $2
  AND entity_id = $3
  AND deleted_at IS NULL`, familyID, integrationID, entityID))
	if errors.Is(err, sql.ErrNoRows) {
		return homeassistant.HAEntity{}, notFound("Home Assistant entity", err)
	}
	if err != nil {
		return homeassistant.HAEntity{}, fmt.Errorf("get Home Assistant entity: %w", err)
	}
	return entity, nil
}

func (r *EntityRepository) List(ctx context.Context, familyID, integrationID string) ([]homeassistant.HAEntity, error) {
	if err := requireDB(r.db); err != nil {
		return nil, err
	}
	return listEntities(ctx, r.db, familyID, integrationID)
}

func listEntities(ctx context.Context, db querier, familyID, integrationID string) ([]homeassistant.HAEntity, error) {
	query := entitySelect + `
WHERE family_id = $1 AND deleted_at IS NULL`
	args := []any{familyID}
	if integrationID != "" {
		query += ` AND integration_id = $2`
		args = append(args, integrationID)
	}
	query += ` ORDER BY lower(name), entity_id`
	rows, err := db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, fmt.Errorf("list Home Assistant entities: %w", err)
	}
	defer rows.Close()

	result := make([]homeassistant.HAEntity, 0)
	for rows.Next() {
		entity, scanErr := scanEntity(rows)
		if scanErr != nil {
			return nil, fmt.Errorf("scan Home Assistant entity: %w", scanErr)
		}
		result = append(result, entity)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("iterate Home Assistant entities: %w", err)
	}
	return result, nil
}

const entitySelect = `
SELECT id::text, family_id::text, integration_id::text, COALESCE(ha_device_id::text, ''),
       entity_id, domain, name, COALESCE(area_name, ''), capabilities,
       COALESCE(current_state, ''), current_attributes, is_visible,
       is_controllable, last_state_at, created_at, updated_at
FROM ha_entities
`

func scanEntity(row scanner) (homeassistant.HAEntity, error) {
	var entity homeassistant.HAEntity
	var capabilitiesJSON []byte
	var attributesJSON []byte
	err := row.Scan(
		&entity.ID,
		&entity.FamilyID,
		&entity.IntegrationID,
		&entity.DeviceID,
		&entity.EntityID,
		&entity.Domain,
		&entity.Name,
		&entity.AreaName,
		&capabilitiesJSON,
		&entity.CurrentState,
		&attributesJSON,
		&entity.IsVisible,
		&entity.IsControllable,
		&entity.LastStateAt,
		&entity.CreatedAt,
		&entity.UpdatedAt,
	)
	if err != nil {
		return homeassistant.HAEntity{}, err
	}
	if err := json.Unmarshal(capabilitiesJSON, &entity.Capabilities); err != nil {
		return homeassistant.HAEntity{}, fmt.Errorf("decode Home Assistant entity capabilities: %w", err)
	}
	var attributes persistedEntityAttributes
	if len(attributesJSON) > 0 {
		if err := json.Unmarshal(attributesJSON, &attributes); err != nil {
			return homeassistant.HAEntity{}, fmt.Errorf("decode Home Assistant entity attributes: %w", err)
		}
	}
	entity.Source = attributes.Source
	entity.Layout = attributes.Layout
	entity.HVACModes = attributes.HVACModes
	entity.FanModes = attributes.FanModes
	entity.TemperatureMin = attributes.TemperatureMin
	entity.TemperatureMax = attributes.TemperatureMax
	return entity, nil
}
