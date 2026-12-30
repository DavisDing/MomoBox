package familypostgres

import (
	"context"
	"database/sql"

	"github.com/momobox/backend/internal/family"
	"github.com/momobox/backend/internal/store/common"
)

func (r *Repository) Create(ctx context.Context, invite family.Invite) error {
	return common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		if _, err := lockManager(ctx, tx, invite.FamilyID, invite.CreatedBy); err != nil {
			return err
		}
		_, err := tx.ExecContext(ctx, `
		INSERT INTO family_invites
			(id, family_id, created_by_user_id, code_hash, expires_at,
			 max_uses, used_count, created_at)
		VALUES ($1::uuid, $2::uuid, $3::uuid, $4::bytea, $5, $6, $7, $8)`,
			invite.ID, invite.FamilyID, invite.CreatedBy, []byte(invite.CodeHash),
			invite.ExpiresAt, invite.MaxUses, invite.UsedCount, invite.CreatedAt)
		return mapFamilyWriteError(err)
	})
}

const findInviteByHashSQL = `
SELECT id::text, family_id::text, code_hash, expires_at, max_uses,
       used_count, created_by_user_id::text, created_at
FROM family_invites
WHERE code_hash = $1::bytea
  AND revoked_at IS NULL
  AND deleted_at IS NULL
ORDER BY created_at DESC, id
LIMIT 2`

func (r *Repository) FindByHash(ctx context.Context, codeHash string) (family.Invite, error) {
	rows, err := r.db.QueryContext(ctx, findInviteByHashSQL, []byte(codeHash))
	if err != nil {
		return family.Invite{}, err
	}
	defer rows.Close()
	invites, err := scanInvites(rows)
	if err != nil {
		return family.Invite{}, err
	}
	if len(invites) == 0 {
		return family.Invite{}, sql.ErrNoRows
	}
	if len(invites) > 1 {
		return family.Invite{}, &family.ServiceError{Code: family.CodeConflict, Message: "invite hash is ambiguous across families"}
	}
	return invites[0], nil
}

func findInviteForUpdate(ctx context.Context, tx *sql.Tx, codeHash string) (family.Invite, error) {
	rows, err := tx.QueryContext(ctx, `
		SELECT id::text, family_id::text, code_hash, expires_at, max_uses,
		       used_count, created_by_user_id::text, created_at
		FROM family_invites
		WHERE code_hash = $1::bytea
		  AND revoked_at IS NULL
		  AND deleted_at IS NULL
		ORDER BY created_at DESC, id
		LIMIT 2
		FOR UPDATE`, []byte(codeHash))
	if err != nil {
		return family.Invite{}, err
	}
	defer rows.Close()
	invites, err := scanInvites(rows)
	if err != nil {
		return family.Invite{}, err
	}
	if len(invites) == 0 {
		return family.Invite{}, sql.ErrNoRows
	}
	if len(invites) > 1 {
		return family.Invite{}, &family.ServiceError{Code: family.CodeConflict, Message: "invite hash is ambiguous across families"}
	}
	return invites[0], nil
}

type inviteRows interface {
	Next() bool
	Scan(...any) error
	Err() error
}

func scanInvites(rows inviteRows) ([]family.Invite, error) {
	invites := make([]family.Invite, 0, 2)
	for rows.Next() {
		var invite family.Invite
		var codeHash []byte
		if err := rows.Scan(&invite.ID, &invite.FamilyID, &codeHash, &invite.ExpiresAt,
			&invite.MaxUses, &invite.UsedCount, &invite.CreatedBy, &invite.CreatedAt); err != nil {
			return nil, err
		}
		invite.CodeHash = string(codeHash)
		invites = append(invites, invite)
	}
	return invites, rows.Err()
}

var _ family.InviteRepository = (*Repository)(nil)
var _ family.FamilyJoinRepository = (*Repository)(nil)
