package authpostgres

import (
	"context"
	"database/sql"
	"time"

	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/store/common"
)

type RefreshTokenRepository struct{ db *sql.DB }

func NewRefreshTokenRepository(db *sql.DB) *RefreshTokenRepository {
	return &RefreshTokenRepository{db: db}
}

func (r *RefreshTokenRepository) FindByHash(ctx context.Context, tokenHash string) (auth.RefreshTokenRecord, error) {
	return scanRefreshToken(r.db.QueryRowContext(ctx, `
		SELECT rt.id::text, rt.session_id::text, rt.token_hash, rt.user_id::text,
		       COALESCE(rt.family_id::text, ''),
		       CASE WHEN rt.family_id = u.current_family_id THEN COALESCE(rt.device_id::text, '') ELSE '' END,
		       rt.expires_at, rt.created_at, rt.revoked_at,
		       COALESCE(rt.replaced_by_token_id::text, '')
		FROM refresh_tokens AS rt
		JOIN users AS u ON u.id = rt.user_id AND u.deleted_at IS NULL
		WHERE rt.token_hash = $1::bytea
          AND (rt.device_id IS NULL OR EXISTS (
              SELECT 1 FROM sync_devices d
              JOIN family_members fm ON fm.family_id = d.family_id AND fm.user_id = d.user_id AND fm.deleted_at IS NULL
              JOIN families f ON f.id = d.family_id AND f.deleted_at IS NULL
              WHERE d.id = rt.device_id AND d.family_id = rt.family_id
                AND d.user_id = rt.user_id AND d.deleted_at IS NULL AND d.revoked_at IS NULL
          ))`, []byte(tokenHash)))
}

// Acquire device/membership locks before this lock, then token rows. Always
// issue the token UPDATE in a separate statement after taking the account lock.
func lockAccount(ctx context.Context, tx *sql.Tx, userID string) error {
	var id string
	err := tx.QueryRowContext(ctx, `SELECT id::text FROM users WHERE id=$1::uuid FOR UPDATE`, userID).Scan(&id)
	if err == sql.ErrNoRows {
		return &auth.ServiceError{Code: auth.CodeInvalidToken, Message: "account unavailable"}
	}
	return err
}

func lockSessionScope(ctx context.Context, tx *sql.Tx, userID, familyID, deviceID string) error {
	if deviceID != "" {
		var activeID string
		err := tx.QueryRowContext(ctx, `
SELECT d.id::text FROM sync_devices d
JOIN family_members fm ON fm.family_id = d.family_id AND fm.user_id = d.user_id AND fm.deleted_at IS NULL
JOIN families f ON f.id = d.family_id AND f.deleted_at IS NULL
WHERE d.id=$1::uuid AND d.family_id=$2::uuid AND d.user_id=$3::uuid AND d.revoked_at IS NULL AND d.deleted_at IS NULL
FOR SHARE OF d,fm,f`, deviceID, familyID, userID).Scan(&activeID)
		if err == sql.ErrNoRows {
			return &auth.ServiceError{Code: auth.CodeRefreshRevoked, Message: "refresh token device is revoked or membership is inactive"}
		}
		if err != nil {
			return err
		}
	}
	return lockAccount(ctx, tx, userID)
}

func (r *RefreshTokenRepository) Create(ctx context.Context, record auth.RefreshTokenRecord) error {
	return common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		return CreateSessionTx(ctx, tx, record)
	})
}

// CreateSessionTx is also used during invited registration so a failed
// session write rolls back the application and its invitation use.
func CreateSessionTx(ctx context.Context, tx *sql.Tx, record auth.RefreshTokenRecord) error {
	if err := lockSessionScope(ctx, tx, record.UserID, record.FamilyID, record.DeviceID); err != nil {
		return err
	}
	result, err := tx.ExecContext(ctx, createRefreshTokenSQL,
		record.ID, record.UserID, record.DeviceID, []byte(record.TokenHash), record.ExpiresAt, record.CreatedAt, record.FamilyID)
	if common.HasSQLState(err, common.SQLStateUniqueViolation) {
		return &auth.ServiceError{Code: auth.CodeConflict, Message: "refresh token already exists", Cause: err}
	}
	if err != nil {
		return err
	}
	count, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if count == 0 {
		return &auth.ServiceError{Code: auth.CodeConflict, Message: "current family or device is unavailable"}
	}
	return nil
}

const createRefreshTokenSQL = `
WITH device_scope AS (
	SELECT d.id, d.family_id
	FROM sync_devices AS d
	JOIN users AS u ON u.id = $2::uuid AND u.current_family_id = d.family_id
	WHERE d.id = NULLIF($3, '')::uuid
	  AND d.user_id = $2::uuid
	  AND d.deleted_at IS NULL
	  AND d.revoked_at IS NULL
)
INSERT INTO refresh_tokens
	(id, session_id, user_id, family_id, device_id, token_hash, expires_at, created_at, session_family_id)
SELECT $1::uuid, $1::uuid, u.id, scope.family_id, scope.id, $4::bytea, $5, $6, u.current_family_id
FROM users u
LEFT JOIN device_scope AS scope ON TRUE
WHERE u.id = $2::uuid AND u.deleted_at IS NULL
  AND u.current_family_id IS NOT DISTINCT FROM NULLIF($7, '')::uuid
  AND (u.current_family_id IS NULL OR EXISTS (
      SELECT 1 FROM family_members fm JOIN families f ON f.id = fm.family_id AND f.deleted_at IS NULL
      WHERE fm.user_id = u.id AND fm.family_id = u.current_family_id AND fm.deleted_at IS NULL
  ))
  AND (NULLIF($3, '') IS NULL OR scope.id IS NOT NULL)`

func (r *RefreshTokenRepository) Rotate(ctx context.Context, oldHash string, replacement auth.RefreshTokenRecord, now time.Time) error {
	return common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		var oldID, userID, sessionID string
		var familyID, deviceID, currentFamilyID sql.NullString
		var revokedAt sql.NullTime
		// Read immutable token scope first; lock the device before the token,
		// matching device revocation's lock order and avoiding a rotation/revoke
		// deadlock. The token itself is re-read under lock below.
		err := tx.QueryRowContext(ctx, `SELECT user_id::text, family_id::text, device_id::text FROM refresh_tokens WHERE token_hash=$1::bytea`, []byte(oldHash)).Scan(&userID, &familyID, &deviceID)
		if err != nil {
			return err
		}
		lockDeviceID, lockFamilyID := deviceID.String, familyID.String
		if replacement.DeviceID != "" {
			if deviceID.Valid && deviceID.String != replacement.DeviceID {
				return &auth.ServiceError{Code: auth.CodeConflict, Message: "refresh token cannot switch registered devices"}
			}
			lockDeviceID, lockFamilyID = replacement.DeviceID, replacement.FamilyID
		}
		if err := lockSessionScope(ctx, tx, userID, lockFamilyID, lockDeviceID); err != nil {
			return err
		}
		err = tx.QueryRowContext(ctx, `
			SELECT rt.id::text, rt.user_id::text, rt.family_id::text,
			       rt.device_id::text, rt.revoked_at, u.current_family_id::text, rt.session_id::text
			FROM refresh_tokens AS rt
			JOIN users AS u ON u.id = rt.user_id AND u.deleted_at IS NULL
			WHERE rt.token_hash = $1::bytea
			  AND (u.current_family_id IS NULL OR EXISTS (
			      SELECT 1 FROM family_members fm JOIN families f ON f.id=fm.family_id AND f.deleted_at IS NULL
			      WHERE fm.user_id=u.id AND fm.family_id=u.current_family_id AND fm.deleted_at IS NULL
			  ))
			FOR UPDATE OF rt, u`, []byte(oldHash)).Scan(
			&oldID, &userID, &familyID, &deviceID, &revokedAt, &currentFamilyID, &sessionID,
		)
		if err == sql.ErrNoRows {
			return &auth.ServiceError{Code: auth.CodeRefreshRevoked, Message: "session membership unavailable"}
		}
		if err != nil {
			return err
		}
		if revokedAt.Valid {
			return &auth.ServiceError{Code: auth.CodeRefreshRevoked, Message: "refresh token has been revoked"}
		}
		if replacement.UserID != userID || replacement.FamilyID != currentFamilyID.String {
			return &auth.ServiceError{Code: auth.CodeConflict, Message: "refresh token target family changed during rotation"}
		}

		var replacementFamilyID, replacementDeviceID any
		if replacement.DeviceID != "" {
			if deviceID.Valid && (!familyID.Valid ||
				replacement.FamilyID != familyID.String || replacement.DeviceID != deviceID.String) {
				return &auth.ServiceError{Code: auth.CodeConflict, Message: "refresh token device scope changed during rotation"}
			}
			replacementFamilyID = replacement.FamilyID
			replacementDeviceID = replacement.DeviceID
		} else {
			// MATCH FULL on (device_id, family_id) requires both values to be
			// NULL. Dropping an existing device is valid only when its family is
			// no longer the user's current family; same-family rotation preserves it.
			if deviceID.Valid && familyID.Valid && familyID.String == currentFamilyID.String {
				return &auth.ServiceError{Code: auth.CodeConflict, Message: "same-family refresh rotation must preserve the device"}
			}
			replacementFamilyID = nil
			replacementDeviceID = nil
		}
		_, err = tx.ExecContext(ctx, `
			INSERT INTO refresh_tokens
				(id, user_id, family_id, device_id, token_hash, expires_at, created_at, session_id, session_family_id)
			VALUES ($1::uuid, $2::uuid, $3::uuid, $4::uuid, $5::bytea, $6, $7, $8::uuid, $9::uuid)`,
			replacement.ID, userID, replacementFamilyID, replacementDeviceID, []byte(replacement.TokenHash), replacement.ExpiresAt, replacement.CreatedAt, sessionID, currentFamilyID)
		if common.HasSQLState(err, common.SQLStateUniqueViolation) {
			return &auth.ServiceError{Code: auth.CodeConflict, Message: "replacement refresh token already exists", Cause: err}
		}
		if err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `
			UPDATE refresh_tokens
			SET revoked_at = $2, last_used_at = $2, replaced_by_token_id = $3::uuid
			WHERE id = $1::uuid`, oldID, now, replacement.ID)
		return err
	})
}

func (r *RefreshTokenRepository) RevokeSession(ctx context.Context, userID, sessionID string, now time.Time) error {
	if userID == "" || sessionID == "" {
		return &auth.ServiceError{Code: auth.CodeInvalidToken, Message: "authenticated session required"}
	}
	return common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		if err := lockAccount(ctx, tx, userID); err != nil {
			return err
		}
		_, err := tx.ExecContext(ctx, `
UPDATE refresh_tokens SET revoked_at=$3, last_used_at=$3
WHERE user_id=$1::uuid AND session_id=$2::uuid AND revoked_at IS NULL`, userID, sessionID, now)
		return err
	})
}

func (r *RefreshTokenRepository) RevokeUser(ctx context.Context, userID string) error {
	if userID == "" {
		return &auth.ServiceError{Code: auth.CodeInvalidToken, Message: "account required"}
	}
	return common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		if err := lockAccount(ctx, tx, userID); err != nil {
			return err
		}
		_, err := tx.ExecContext(ctx, `
UPDATE refresh_tokens SET revoked_at=CURRENT_TIMESTAMP
WHERE user_id=$1::uuid AND revoked_at IS NULL`, userID)
		return err
	})
}

// Only the deployment operator can serialize writes across all users.
func (r *RefreshTokenRepository) RevokeAll(ctx context.Context) error {
	return common.WithTx(ctx, r.db, nil, func(tx *sql.Tx) error {
		if _, err := tx.ExecContext(ctx, "LOCK TABLE refresh_tokens IN EXCLUSIVE MODE"); err != nil {
			return err
		}
		_, err := tx.ExecContext(ctx, "UPDATE refresh_tokens SET revoked_at=CURRENT_TIMESTAMP WHERE revoked_at IS NULL")
		return err
	})
}

func scanRefreshToken(row rowScanner) (auth.RefreshTokenRecord, error) {
	var record auth.RefreshTokenRecord
	var tokenHash []byte
	var revokedAt sql.NullTime
	err := row.Scan(&record.ID, &record.SessionID, &tokenHash, &record.UserID, &record.FamilyID, &record.DeviceID,
		&record.ExpiresAt, &record.CreatedAt, &revokedAt, &record.ReplacedBy)
	if err != nil {
		return auth.RefreshTokenRecord{}, err
	}
	record.TokenHash = string(tokenHash)
	if revokedAt.Valid {
		value := revokedAt.Time.UTC()
		record.RevokedAt = &value
	}
	return record, nil
}

var _ auth.RefreshTokenRepository = (*RefreshTokenRepository)(nil)
