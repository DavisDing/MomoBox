package familypostgres

import (
	"context"
	"database/sql"
	"errors"
	"strings"

	"github.com/momobox/backend/internal/family"
	"github.com/momobox/backend/internal/store/common"
)

// The role in an access token can have changed while a request was in flight.
// Hold the membership until the protected read or write finishes.
func lockManager(ctx context.Context, tx *sql.Tx, familyID, actorID string) (family.Role, error) {
	var role family.Role
	err := tx.QueryRowContext(ctx, `SELECT m.role FROM family_members m
JOIN families f ON f.id = m.family_id AND f.deleted_at IS NULL
JOIN users u ON u.id = m.user_id AND u.current_family_id = m.family_id AND u.deleted_at IS NULL
WHERE m.family_id = $1 AND m.user_id = $2 AND m.deleted_at IS NULL
FOR SHARE OF m, f, u`, familyID, actorID).Scan(&role)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && !family.CanReviewJoinRequests(role)) {
		return "", &family.ServiceError{Code: family.CodeForbidden, Message: "active family manager required"}
	}
	return role, err
}

func (r *Repository) SetMemberRole(ctx context.Context, familyID, actorID, targetID string, role family.Role) error {
	return r.changeMember(ctx, familyID, actorID, targetID, &role)
}

func (r *Repository) RemoveMember(ctx context.Context, familyID, actorID, targetID string) error {
	return r.changeMember(ctx, familyID, actorID, targetID, nil)
}

func (r *Repository) changeMember(ctx context.Context, familyID, actorID, targetID string, role *family.Role) error {
	denied := &family.ServiceError{Code: family.CodeForbidden, Message: "member change not allowed"}
	if strings.EqualFold(actorID, targetID) {
		return denied
	}
	return common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		actor, err := lockManager(ctx, tx, familyID, actorID)
		if err != nil {
			return err
		}
		if role == nil {
			if err := common.LockDeviceRegistration(ctx, tx, familyID, targetID); err != nil {
				return err
			}
			// Refresh, sync and revocation lock devices before membership.
			if _, err := tx.ExecContext(ctx, `SELECT id FROM sync_devices
WHERE family_id = $1 AND user_id = $2 AND revoked_at IS NULL AND deleted_at IS NULL
ORDER BY id FOR UPDATE`, familyID, targetID); err != nil {
				return err
			}
		}
		var target family.Role
		// Limit the target before taking a write lock so two admins cannot
		// deadlock trying to remove each other.
		err = tx.QueryRowContext(ctx, `SELECT role FROM family_members
WHERE family_id = $1 AND user_id = $2 AND deleted_at IS NULL
  AND user_id <> $3 AND (role = 'member' OR ($4 AND role = 'admin'))
FOR UPDATE`, familyID, targetID, actorID, actor == family.RoleOwner).Scan(&target)
		if errors.Is(err, sql.ErrNoRows) {
			return denied
		}
		if err != nil {
			return err
		}
		if role != nil {
			if !family.CanSetMemberRole(actor, target, *role) {
				return denied
			}
			_, err = tx.ExecContext(ctx, `UPDATE family_members SET role = $3
WHERE family_id = $1 AND user_id = $2`, familyID, targetID, *role)
			return mapFamilyWriteError(err)
		}
		if !family.CanRemoveMember(actor, target) {
			return denied
		}
		// Retire only currently active registrations. A deliberate device
		// revocation stays visible and cannot be bypassed on re-entry.
		if _, err = tx.ExecContext(ctx, `UPDATE sync_devices
SET revoked_at = CURRENT_TIMESTAMP, deleted_at = CURRENT_TIMESTAMP
WHERE family_id = $1 AND user_id = $2 AND revoked_at IS NULL AND deleted_at IS NULL`, familyID, targetID); err != nil {
			return err
		}
		// The existing membership triggers retire personal HA grants (0014),
		// revoke family and setup sessions (0016), and remove floor access (0017).
		if _, err = tx.ExecContext(ctx, `UPDATE family_members SET deleted_at = CURRENT_TIMESTAMP
WHERE family_id = $1 AND user_id = $2`, familyID, targetID); err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `UPDATE users SET current_family_id = NULL, updated_at = CURRENT_TIMESTAMP
WHERE id = $2 AND current_family_id = $1`, familyID, targetID)
		return err
	})
}
