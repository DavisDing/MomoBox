package hapostgres

import (
	"context"
	"database/sql"
	"errors"

	"github.com/momobox/backend/internal/homeassistant"
)

var _ homeassistant.GrantStore = (*PermissionRepository)(nil)

func (r *PermissionRepository) ReviewGrants(ctx context.Context, actor homeassistant.Actor, req homeassistant.GrantRequest) (homeassistant.GrantResult, error) {
	if err := requireDB(r.db); err != nil {
		return homeassistant.GrantResult{}, err
	}
	// Repeatable read also rejects a concurrent single-row manual grant via
	// ON CONFLICT, including when the permission was absent at preview time.
	preview := req.Operation == "preview"
	tx, err := r.db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelRepeatableRead, ReadOnly: preview})
	if err != nil {
		return homeassistant.GrantResult{}, err
	}
	defer rollback(tx)
	lock := ""
	if !preview {
		lock = " FOR UPDATE"
	}
	var role string
	err = tx.QueryRowContext(ctx, `SELECT role FROM family_members
WHERE family_id = $1 AND user_id = $2 AND deleted_at IS NULL`+lock, actor.FamilyID, actor.UserID).Scan(&role)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return homeassistant.GrantResult{}, err
	}
	if homeassistant.Role(role) != actor.Role || !actor.Role.CanManagePermissions() {
		return homeassistant.GrantResult{}, &homeassistant.BusinessError{Code: homeassistant.CodeForbidden, Message: "administrator membership required"}
	}
	var target homeassistant.GrantTarget
	err = tx.QueryRowContext(ctx, `SELECT m.user_id::text, u.nickname, u.email, m.role, m.id::text, m.joined_at
FROM family_members m JOIN users u ON u.id = m.user_id
WHERE m.family_id = $1 AND m.user_id = $2 AND m.deleted_at IS NULL AND u.deleted_at IS NULL`+lock,
		actor.FamilyID, req.UserID).Scan(&target.UserID, &target.Nickname, &target.Email, &target.Role, &target.MembershipID, &target.JoinedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return homeassistant.GrantResult{}, notFound("family account", err)
	}
	if err != nil {
		return homeassistant.GrantResult{}, err
	}
	integration, err := scanIntegration(tx.QueryRowContext(ctx, integrationSelect+
		` WHERE family_id = $1 AND id = $2 AND deleted_at IS NULL`+lock, actor.FamilyID, req.IntegrationID))
	if errors.Is(err, sql.ErrNoRows) {
		return homeassistant.GrantResult{}, notFound("Home Assistant integration", err)
	}
	if err != nil {
		return homeassistant.GrantResult{}, err
	}
	// Lock the reviewed rows too. A layout change may have committed while
	// we were waiting for the integration lock without updating that row.
	rows, err := tx.QueryContext(ctx, entitySelect+`
WHERE family_id = $1 AND integration_id = $2 AND deleted_at IS NULL
ORDER BY lower(name), entity_id`+lock, actor.FamilyID, req.IntegrationID)
	if err != nil {
		return homeassistant.GrantResult{}, err
	}
	defer rows.Close()
	var entities []homeassistant.HAEntity
	for rows.Next() {
		entity, err := scanEntity(rows)
		if err != nil {
			return homeassistant.GrantResult{}, err
		}
		entities = append(entities, entity)
	}
	if err := rows.Err(); err != nil {
		return homeassistant.GrantResult{}, err
	}
	grants, err := tx.QueryContext(ctx, permissionSelect+`
WHERE p.family_id = $1 AND e.integration_id = $2 AND p.role = $3
  AND (p.user_id IS NULL OR p.user_id = $4)
  AND p.deleted_at IS NULL AND e.deleted_at IS NULL`+lock, actor.FamilyID, req.IntegrationID, string(target.Role), target.UserID)
	if err != nil {
		return homeassistant.GrantResult{}, err
	}
	defer grants.Close()
	var permissions []homeassistant.EntityPermission
	for grants.Next() {
		p, err := scanPermission(grants)
		if err != nil {
			return homeassistant.GrantResult{}, err
		}
		permissions = append(permissions, p)
	}
	if err := grants.Err(); err != nil {
		return homeassistant.GrantResult{}, err
	}
	result, updates, err := homeassistant.PlanGrants(actor, req, target, integration, entities, permissions)
	if err != nil {
		return homeassistant.GrantResult{}, err
	}
	for _, p := range updates {
		if err := upsertPermission(ctx, tx, p); err != nil {
			return homeassistant.GrantResult{}, err
		}
	}
	if err := tx.Commit(); err != nil {
		return homeassistant.GrantResult{}, err
	}
	return result, nil
}
