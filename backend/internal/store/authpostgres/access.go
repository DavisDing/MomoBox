package authpostgres

import (
	"context"
	"database/sql"

	"github.com/momobox/backend/internal/auth"
)

// AccessAuthorizer rechecks current authorization for already signed claims.
// Roles in old JWTs never override current membership or device revocation.
type AccessAuthorizer struct{ db *sql.DB }

func NewAccessAuthorizer(db *sql.DB) *AccessAuthorizer { return &AccessAuthorizer{db: db} }
func (r *AccessAuthorizer) AuthorizeClaims(ctx context.Context, claims auth.AccessTokenClaims) (auth.AccessTokenClaims, error) {
	if claims.SessionID == "" {
		return auth.AccessTokenClaims{}, &auth.ServiceError{Code: auth.CodeInvalidToken, Message: "session refresh required"}
	}
	var role string
	err := r.db.QueryRowContext(ctx, `
SELECT COALESCE(fm.role, '')
FROM users u
JOIN refresh_tokens rt ON rt.user_id = u.id AND rt.session_id = $4::uuid
  AND rt.revoked_at IS NULL AND rt.expires_at > CURRENT_TIMESTAMP
LEFT JOIN families f ON f.id = u.current_family_id AND f.deleted_at IS NULL
LEFT JOIN family_members fm ON fm.family_id = f.id AND fm.user_id = u.id AND fm.deleted_at IS NULL
WHERE u.id = $2::uuid AND u.deleted_at IS NULL
  AND u.current_family_id IS NOT DISTINCT FROM NULLIF($1, '')::uuid
  AND (u.current_family_id IS NULL OR fm.role IN ('owner', 'admin', 'member'))
  AND rt.session_family_id IS NOT DISTINCT FROM u.current_family_id
  AND rt.device_id IS NOT DISTINCT FROM NULLIF($3, '')::uuid
  AND (rt.device_id IS NULL OR (rt.family_id = fm.family_id AND EXISTS (
    SELECT 1 FROM sync_devices d WHERE d.id = rt.device_id
      AND d.family_id = fm.family_id AND d.user_id = fm.user_id
      AND d.revoked_at IS NULL AND d.deleted_at IS NULL
  )))`, claims.FamilyID, claims.UserID, claims.DeviceID, claims.SessionID).Scan(&role)
	if err != nil {
		return auth.AccessTokenClaims{}, &auth.ServiceError{Code: auth.CodeInvalidToken, Message: "current family membership or device is unavailable", Cause: err}
	}
	claims.Role = role
	return claims, nil
}
