package common

import (
	"context"
	"database/sql"
)

// LockDeviceRegistration prevents a new device appearing between a member
// removal's device locks and membership lock. Device-scoped refresh and sync
// already lock an existing device before the membership.
func LockDeviceRegistration(ctx context.Context, tx *sql.Tx, familyID, userID string) error {
	_, err := tx.ExecContext(ctx, `SELECT pg_advisory_xact_lock(hashtextextended(
    'momobox:registration:' || $1::uuid::text || ':' || $2::uuid::text, 0))`, familyID, userID)
	return err
}
