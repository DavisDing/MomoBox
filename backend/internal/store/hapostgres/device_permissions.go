package hapostgres

import (
	"context"
	"database/sql"
	"errors"
	"sort"

	"github.com/momobox/backend/internal/homeassistant"
)

func (r *PermissionRepository) SaveDevicePermissions(ctx context.Context, actor homeassistant.Actor, requests []homeassistant.PermissionRequest) error {
	if err := requireDB(r.db); err != nil {
		return err
	}
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer rollback(tx)

	first := requests[0]
	// Lock both memberships in a consistent order before locking the integration.
	users := []string{actor.UserID}
	if first.UserID != "" && first.UserID != actor.UserID {
		users = append(users, first.UserID)
	}
	sort.Strings(users)
	for _, id := range users {
		var role string
		err := tx.QueryRowContext(ctx, `SELECT role FROM family_members
WHERE family_id = $1 AND user_id = $2 AND deleted_at IS NULL FOR SHARE`, actor.FamilyID, id).Scan(&role)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return err
		}
		if errors.Is(err, sql.ErrNoRows) || (id == actor.UserID && role != string(actor.Role)) ||
			(id == first.UserID && role != string(first.Role)) {
			return &homeassistant.BusinessError{Code: homeassistant.CodeForbidden, Message: "account membership changed"}
		}
	}
	var locked string
	err = tx.QueryRowContext(ctx, `SELECT id::text FROM ha_integrations
WHERE family_id = $1 AND id = $2 AND enabled AND deleted_at IS NULL FOR UPDATE`,
		actor.FamilyID, first.IntegrationID).Scan(&locked)
	if errors.Is(err, sql.ErrNoRows) {
		return notFound("Home Assistant integration", err)
	}
	if err != nil {
		return err
	}

	for _, req := range requests {
		entity, err := scanEntity(tx.QueryRowContext(ctx, entitySelect+`
WHERE family_id = $1 AND integration_id = $2 AND id = $3 AND deleted_at IS NULL FOR UPDATE`,
			actor.FamilyID, locked, req.EntityRowID))
		if errors.Is(err, sql.ErrNoRows) {
			return notFound("Home Assistant entity", err)
		}
		if err != nil {
			return err
		}
		permission, err := homeassistant.ResolveDevicePermission(ctx, actor, req, entity)
		if err != nil {
			return err
		}
		if err := upsertPermission(ctx, tx, permission); err != nil {
			return err
		}
	}
	return tx.Commit()
}
