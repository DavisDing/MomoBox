package hapostgres

import (
	"context"
	"github.com/momobox/backend/internal/homeassistant"
)

var _ homeassistant.FloorAccessStore = (*PermissionRepository)(nil)

func (r *PermissionRepository) FloorUsers(ctx context.Context, a homeassistant.Actor, id string) ([]string, error) {
	rows, err := r.db.QueryContext(ctx, `SELECT p.user_id::text FROM ha_floor_access p
 JOIN family_members m USING (family_id,user_id)
 WHERE p.family_id=$1 AND p.integration_id=$2 AND m.deleted_at IS NULL
 AND (p.user_id=$3 OR $4) ORDER BY 1`, a.FamilyID, id, a.UserID, a.Role.CanManagePermissions())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var users []string
	for rows.Next() {
		var user string
		if err := rows.Scan(&user); err != nil {
			return nil, err
		}
		users = append(users, user)
	}
	return users, rows.Err()
}

func (r *PermissionRepository) SetFloorAccess(ctx context.Context, a homeassistant.Actor, id string, g homeassistant.FloorGrant) error {
	if !a.Role.CanManagePermissions() || g.View == nil {
		return notFound("floor grant", nil)
	}
	if !*g.View {
		_, err := r.db.ExecContext(ctx, `DELETE FROM ha_floor_access WHERE family_id=$1 AND integration_id=$2 AND user_id=$3`, a.FamilyID, id, g.UserID)
		return err
	}
	result, err := r.db.ExecContext(ctx, `WITH target AS (
 SELECT i.family_id,i.id,m.user_id FROM ha_integrations i JOIN family_members m USING(family_id)
 WHERE i.family_id=$1 AND i.id=$2 AND i.deleted_at IS NULL AND i.enabled
 AND m.user_id=$3 AND m.deleted_at IS NULL AND m.role <> 'owner'
 FOR SHARE OF i,m)
 INSERT INTO ha_floor_access (family_id,integration_id,user_id)
 SELECT * FROM target ON CONFLICT(integration_id,user_id) DO UPDATE SET user_id=EXCLUDED.user_id`, a.FamilyID, id, g.UserID)
	if err != nil {
		return err
	}
	return requireAffected(result, "floor member")
}
