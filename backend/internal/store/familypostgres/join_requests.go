package familypostgres

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/family"
	"github.com/momobox/backend/internal/store/authpostgres"
	"github.com/momobox/backend/internal/store/common"
)

const requestQuery = `
SELECT r.id::text, r.family_id::text, u.id::text, u.email, u.nickname,
       r.status, r.created_at, r.reviewed_at, COALESCE(r.reviewed_by::text, '')
FROM family_join_requests r
JOIN users u ON u.id = r.applicant_id AND u.deleted_at IS NULL
JOIN families f ON f.id = r.family_id AND f.deleted_at IS NULL`

func scanRequest(row interface{ Scan(...any) error }) (family.JoinRequest, error) {
	var result family.JoinRequest
	err := row.Scan(&result.ID, &result.FamilyID, &result.Applicant.ID, &result.Applicant.Email,
		&result.Applicant.Nickname, &result.Status, &result.CreatedAt, &result.ReviewedAt, &result.ReviewedBy)
	return result, err
}

func (r *Repository) LatestJoinRequest(ctx context.Context, userID string) (family.JoinRequest, error) {
	// A removed member must not see the previous approval as a current one.
	request, err := scanRequest(r.db.QueryRowContext(ctx, requestQuery+`
WHERE r.id = (
    SELECT id FROM family_join_requests WHERE applicant_id = $1::uuid
    ORDER BY created_at DESC, id DESC LIMIT 1
) AND (r.status <> 'approved' OR u.current_family_id = r.family_id)`, userID))
	if errors.Is(err, sql.ErrNoRows) {
		return family.JoinRequest{}, nil
	}
	return request, err
}

var _ auth.InvitedRegistration = (*Repository)(nil)

type invitedAccount struct {
	auth.StoredUser
	session auth.RefreshTokenRecord
}

func (r *Repository) CreateInvited(ctx context.Context, user auth.StoredUser, hash string, session auth.RefreshTokenRecord) error {
	if session.UserID != user.ID || session.DeviceID != "" || session.FamilyID != "" {
		return &auth.ServiceError{Code: auth.CodeValidation, Message: "expected an unscoped applicant session"}
	}
	_, err := r.apply(ctx, hash, user.ID, &invitedAccount{user, session}, session.CreatedAt)
	return err
}

func (r *Repository) JoinWithInvite(ctx context.Context, hash, userID string, now time.Time) (family.JoinRequest, error) {
	return r.apply(ctx, hash, userID, nil, now)
}

// Registration and an existing account use the same redemption transaction.
// Never select a family or create a membership while the request is pending.
func (r *Repository) apply(ctx context.Context, hash, userID string, newUser *invitedAccount, now time.Time) (family.JoinRequest, error) {
	var result family.JoinRequest
	err := common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		invite, err := findInviteForUpdate(ctx, tx, hash)
		if errors.Is(err, sql.ErrNoRows) {
			return &family.ServiceError{Code: family.CodeInviteInvalid, Message: "invite code is invalid"}
		}
		if err != nil {
			return err
		}
		var active string
		err = tx.QueryRowContext(ctx, `SELECT id::text FROM families
WHERE id = $1::uuid AND deleted_at IS NULL FOR SHARE`, invite.FamilyID).Scan(&active)
		if errors.Is(err, sql.ErrNoRows) {
			return &family.ServiceError{Code: family.CodeInviteInvalid, Message: "invite code is invalid"}
		}
		if err != nil {
			return err
		}
		if newUser == nil {
			// Serialize submissions for the same account even with different
			// codes. A retry of the last use returns its pending request.
			var current sql.NullString
			err = tx.QueryRowContext(ctx, `SELECT current_family_id::text FROM users
WHERE id = $1::uuid AND deleted_at IS NULL FOR UPDATE`, userID).Scan(&current)
			if errors.Is(err, sql.ErrNoRows) {
				return &family.ServiceError{Code: family.CodeUnauthorized, Message: "account unavailable"}
			}
			if err != nil {
				return err
			}
			var member bool
			if err = tx.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM family_members
WHERE family_id = $1 AND user_id = $2 AND deleted_at IS NULL)`, invite.FamilyID, userID).Scan(&member); err != nil {
				return err
			}
			if member || current.Valid {
				return &family.ServiceError{Code: family.CodeAlreadyMember, Message: "already a family member"}
			}
			pending, err := scanRequest(tx.QueryRowContext(ctx, requestQuery+`
WHERE r.applicant_id = $1 AND r.status = 'pending'`, userID))
			if err == nil {
				if pending.FamilyID != invite.FamilyID {
					return &family.ServiceError{Code: family.CodeConflict, Message: "another request is pending"}
				}
				result = pending
				return nil
			}
			if !errors.Is(err, sql.ErrNoRows) {
				return err
			}
		}
		if !invite.ExpiresAt.After(now) {
			return &family.ServiceError{Code: family.CodeInviteExpired, Message: "invite code has expired"}
		}
		if invite.RemainingUses() <= 0 {
			return &family.ServiceError{Code: family.CodeInviteExhausted, Message: "invite code has no remaining uses"}
		}
		if newUser != nil {
			_, err = tx.ExecContext(ctx, `INSERT INTO users(id, email, nickname, password_hash)
VALUES ($1::uuid, lower($2), $3, $4)`, userID, newUser.Email, newUser.Nickname, newUser.PasswordHash)
			if common.HasSQLState(err, common.SQLStateUniqueViolation) {
				return &auth.ServiceError{Code: auth.CodeEmailAlreadyExists, Message: "email already exists"}
			}
			if err != nil {
				return err
			}
		}
		// A competing transaction may have held a lock past the expiry.
		err = tx.QueryRowContext(ctx, `UPDATE family_invites SET used_count = used_count + 1
WHERE id = $1 AND family_id = $2 AND expires_at > clock_timestamp()
RETURNING id::text`, invite.ID, invite.FamilyID).Scan(&active)
		if errors.Is(err, sql.ErrNoRows) {
			return &family.ServiceError{Code: family.CodeInviteExpired, Message: "invite code has expired"}
		}
		if err != nil {
			return err
		}
		var id string
		err = tx.QueryRowContext(ctx, `INSERT INTO family_join_requests (family_id, applicant_id, invite_id)
VALUES ($1, $2, $3) RETURNING id::text`, invite.FamilyID, userID, invite.ID).Scan(&id)
		if err != nil {
			return mapFamilyWriteError(err)
		}
		if newUser != nil {
			return authpostgres.CreateSessionTx(ctx, tx, newUser.session)
		}
		result, err = scanRequest(tx.QueryRowContext(ctx, requestQuery+" WHERE r.id = $1", id))
		return err
	})
	return result, err
}

func (r *Repository) ListJoinRequests(ctx context.Context, familyID, actorID string) ([]family.JoinRequest, error) {
	result := []family.JoinRequest{}
	err := common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		if _, err := lockManager(ctx, tx, familyID, actorID); err != nil {
			return err
		}
		rows, err := tx.QueryContext(ctx, requestQuery+`
WHERE r.family_id = $1 AND r.status = 'pending' ORDER BY r.created_at, r.id`, familyID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			item, err := scanRequest(rows)
			if err != nil {
				return err
			}
			result = append(result, item)
		}
		return rows.Err()
	})
	return result, err
}

func (r *Repository) ReviewJoinRequest(ctx context.Context, familyID, actorID, requestID string, approve bool, now time.Time) (family.JoinRequest, error) {
	var result family.JoinRequest
	err := common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		if _, err := lockManager(ctx, tx, familyID, actorID); err != nil {
			return err
		}
		request, err := scanRequest(tx.QueryRowContext(ctx, requestQuery+`
WHERE r.family_id = $1 AND r.id = $2 FOR UPDATE OF r`, familyID, requestID))
		if errors.Is(err, sql.ErrNoRows) {
			return &family.ServiceError{Code: family.CodeNotFound, Message: "join request not found"}
		}
		if err != nil {
			return err
		}
		if strings.EqualFold(actorID, request.Applicant.ID) {
			return &family.ServiceError{Code: family.CodeForbidden, Message: "cannot review own request"}
		}
		if request.Status != family.JoinPending {
			return &family.ServiceError{Code: family.CodeConflict, Message: "join request already reviewed"}
		}
		status := family.JoinRejected
		if approve {
			status = family.JoinApproved
			if err := activateMember(ctx, tx, familyID, request.Applicant.ID, now); err != nil {
				return err
			}
		}
		_, err = tx.ExecContext(ctx, `UPDATE family_join_requests
SET status = $3, reviewed_by = $4, reviewed_at = $5
WHERE family_id = $1 AND id = $2 AND status = 'pending'`, familyID, requestID, status, actorID, now)
		if err != nil {
			return mapFamilyWriteError(err)
		}
		result, err = scanRequest(tx.QueryRowContext(ctx, requestQuery+" WHERE r.id = $1", requestID))
		return err
	})
	return result, err
}

func activateMember(ctx context.Context, tx *sql.Tx, familyID, userID string, now time.Time) error {
	// Lock membership before account, matching session revocation. Never
	// overwrite an active role or switch a member's existing workspace.
	var id string
	err := tx.QueryRowContext(ctx, `INSERT INTO family_members(family_id, user_id, role, joined_at)
VALUES ($1, $2, 'member', $3)
ON CONFLICT (family_id, user_id) DO UPDATE
SET role = 'member', joined_at = EXCLUDED.joined_at, deleted_at = NULL
WHERE family_members.deleted_at IS NOT NULL RETURNING id::text`, familyID, userID, now).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		return &family.ServiceError{Code: family.CodeAlreadyMember, Message: "already a family member"}
	}
	if err != nil {
		return mapFamilyWriteError(err)
	}
	err = tx.QueryRowContext(ctx, `UPDATE users SET current_family_id = $2, updated_at = CURRENT_TIMESTAMP
WHERE id = $1 AND deleted_at IS NULL AND current_family_id IS NULL RETURNING id::text`, userID, familyID).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		return &family.ServiceError{Code: family.CodeConflict, Message: "applicant unavailable or already joined"}
	}
	return mapFamilyWriteError(err)
}
