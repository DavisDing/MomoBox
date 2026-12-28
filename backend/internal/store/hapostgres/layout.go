package hapostgres

import (
	"context"
	"fmt"

	"github.com/momobox/backend/internal/homeassistant"
)

var _ homeassistant.LayoutStore = (*EntityRepository)(nil)
var _ homeassistant.DiscoveryStore = (*EntityRepository)(nil)

func (r *EntityRepository) SaveLayouts(ctx context.Context, familyID, integrationID string, layouts map[string]homeassistant.DeviceLayout, revisions map[string]string) error {
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer rollback(tx)
	var locked string
	if err := tx.QueryRowContext(ctx, `SELECT id::text FROM ha_integrations
WHERE family_id = $1 AND id = $2 AND deleted_at IS NULL FOR UPDATE`, familyID, integrationID).Scan(&locked); err != nil {
		return notFound("Home Assistant integration", err)
	}
	for id, layout := range layouts {
		payload, err := marshalJSON(layout)
		if err != nil {
			return err
		}
		res, err := tx.ExecContext(ctx, `UPDATE ha_entities SET
    current_attributes = jsonb_set(current_attributes, '{layout}', $4::jsonb, true),
    updated_at = CURRENT_TIMESTAMP
WHERE family_id = $1 AND integration_id = $2 AND id = $3 AND deleted_at IS NULL
AND COALESCE(current_attributes #>> '{layout,revision}', '') = $5`, familyID, integrationID, id, payload, revisions[id])
		if err != nil {
			return fmt.Errorf("save Home Assistant layout: %w", err)
		}
		if n, err := res.RowsAffected(); err != nil || n != 1 {
			return &homeassistant.BusinessError{Code: homeassistant.CodeInvalidArgument, Message: "device layout changed, refresh and retry"}
		}
	}
	return tx.Commit()
}
