package hapostgres

import (
	"context"
	"database/sql"
	"errors"
	"strings"

	"github.com/momobox/backend/internal/homeassistant"
)

var _ homeassistant.FloorAccessStore = (*PermissionRepository)(nil)

func (r *PermissionRepository) FloorUsers(ctx context.Context, a homeassistant.Actor, id string) ([]string, error) {
	if err := requireDB(r.db); err != nil {
		return nil, err
	}
	// A valid owner can see a plan even with no readers. Distinguish that
	// case from an owner whose membership changed while HA was responding.
	rows, err := r.db.QueryContext(ctx, `SELECT p.user_id::text
FROM family_members actor
LEFT JOIN (
 SELECT g.family_id,g.user_id FROM ha_floor_access g
 JOIN family_members m USING (family_id,user_id)
 WHERE g.family_id=$1 AND g.integration_id=$2 AND m.deleted_at IS NULL
 AND (g.user_id=$3 OR $4)
) p ON p.family_id=actor.family_id
WHERE actor.family_id=$1 AND actor.user_id=$3 AND actor.role=$5 AND actor.deleted_at IS NULL
ORDER BY 1`, a.FamilyID, id, a.UserID, a.Role.CanManagePermissions(), string(a.Role))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var users []string
	active := false
	for rows.Next() {
		var user sql.NullString
		if err := rows.Scan(&user); err != nil {
			return nil, err
		}
		active = true
		if user.Valid {
			users = append(users, user.String)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if !active {
		return nil, &homeassistant.BusinessError{Code: homeassistant.CodeForbidden, Message: "floor membership changed"}
	}
	return users, nil
}

func (r *PermissionRepository) SetFloorAccess(ctx context.Context, a homeassistant.Actor, id string, g homeassistant.FloorGrant) error {
	if err := requireDB(r.db); err != nil {
		return err
	}
	if !a.Role.CanManagePermissions() || g.View == nil || strings.EqualFold(a.UserID, g.UserID) {
		return notFound("floor grant", nil)
	}
	tx, err := r.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer rollback(tx)
	// Lock the manager and integration before rechecking the right to share.
	// Every grant and revocation for this integration takes the same lock.
	var locked string
	err = tx.QueryRowContext(ctx, `SELECT i.id::text FROM ha_integrations i
 JOIN family_members m USING (family_id)
 WHERE i.family_id=$1 AND i.id=$2 AND i.deleted_at IS NULL
 AND m.user_id=$3 AND m.role=$4 AND m.deleted_at IS NULL
 FOR SHARE OF m FOR UPDATE OF i`, a.FamilyID, id, a.UserID, string(a.Role)).Scan(&locked)
	if errors.Is(err, sql.ErrNoRows) {
		return &homeassistant.BusinessError{Code: homeassistant.CodeForbidden, Message: "floor membership changed"}
	}
	if err != nil {
		return err
	}
	if a.Role != homeassistant.RoleOwner {
		var authorized bool
		err = tx.QueryRowContext(ctx, `SELECT EXISTS (
 SELECT 1 FROM ha_floor_access WHERE family_id=$1 AND integration_id=$2 AND user_id=$3
)`, a.FamilyID, locked, a.UserID).Scan(&authorized)
		if err != nil {
			return err
		}
		if !authorized {
			return &homeassistant.BusinessError{Code: homeassistant.CodeForbidden, Message: "floor sharing access revoked"}
		}
	}
	if !*g.View {
		if _, err := tx.ExecContext(ctx, `DELETE FROM ha_floor_access WHERE family_id=$1 AND integration_id=$2 AND user_id=$3`, a.FamilyID, locked, g.UserID); err != nil {
			return err
		}
		return tx.Commit()
	}
	result, err := tx.ExecContext(ctx, `WITH target AS (
 SELECT i.family_id,i.id,m.user_id FROM ha_integrations i JOIN family_members m USING(family_id)
 WHERE i.family_id=$1 AND i.id=$2 AND i.deleted_at IS NULL AND i.enabled AND i.status <> 'disabled'
 AND m.user_id=$3 AND m.deleted_at IS NULL AND m.role <> 'owner'
 FOR SHARE OF m)
 INSERT INTO ha_floor_access (family_id,integration_id,user_id)
 SELECT * FROM target ON CONFLICT(integration_id,user_id) DO UPDATE SET user_id=EXCLUDED.user_id`, a.FamilyID, locked, g.UserID)
	if err != nil {
		return err
	}
	if err := requireAffected(result, "floor member"); err != nil {
		return err
	}
	return tx.Commit()
}
