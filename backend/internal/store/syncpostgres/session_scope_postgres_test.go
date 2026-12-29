package syncpostgres

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/httpapi"
	"github.com/momobox/backend/internal/store/authpostgres"
)

func TestSessionScopeUpgradeAndRejoin(t *testing.T) {
	f := newImportPostgresFixtureThrough(t, "0015")
	f.exec(t, `UPDATE family_members SET deleted_at=now() WHERE user_id=$1`, importUser)
	// Emulate sessions that predated the original removal trigger.
	f.exec(t, `INSERT INTO refresh_tokens(id,session_id,user_id,family_id,device_id,token_hash,created_at,expires_at)
VALUES ($1,$1,$3,NULL,NULL,'setup',now()-interval '1 day',now()+interval '1 day'),
       ($2,$2,$3,$4,$5,'device',now()-interval '1 day',now()+interval '1 day')`,
		importPlan, importBatch, importUser, importFamily, importDevice)
	f.applyMigration(t, "../../../migrations/0016_session_scope_and_limits.sql")
	f.exec(t, `UPDATE family_members SET deleted_at=NULL, joined_at=now() WHERE user_id=$1`, importUser)
	var total, active int
	if err := f.db.QueryRowContext(f.ctx, `SELECT count(*), count(*) FILTER (WHERE revoked_at IS NULL)
FROM refresh_tokens WHERE user_id=$1`, importUser).Scan(&total, &active); err != nil || total != 2 || active != 0 {
		t.Fatalf("history=%d active=%d after upgrade/rejoin: %v", total, active, err)
	}
}

func TestSessionRevocationConcurrentWithRotation(t *testing.T) {
	for _, scope := range []string{"session", "account", "member"} {
		t.Run(scope, func(t *testing.T) {
			f := newImportPostgresFixture(t)
			repo := authpostgres.NewRefreshTokenRepository(f.db)
			now := time.Now().UTC()
			old := auth.RefreshTokenRecord{
				ID: importPlan, UserID: importUser, FamilyID: importFamily,
				TokenHash: "first", CreatedAt: now, ExpiresAt: now.Add(time.Hour),
			}
			if err := repo.Create(f.ctx, old); err != nil {
				t.Fatal(err)
			}
			next := old
			next.ID, next.TokenHash = importBatch, "second"
			start := make(chan struct{})
			rotated, revoked := make(chan error, 1), make(chan error, 1)
			go func() {
				<-start
				rotated <- repo.Rotate(f.ctx, old.TokenHash, next, now)
			}()
			go func() {
				<-start
				switch scope {
				case "session":
					revoked <- repo.RevokeSession(f.ctx, importUser, old.ID, now)
				case "account":
					revoked <- repo.RevokeUser(f.ctx, importUser)
				case "member":
					_, err := f.db.ExecContext(f.ctx, `UPDATE family_members SET deleted_at=now() WHERE user_id=$1`, importUser)
					revoked <- err
				}
			}()
			close(start)
			rotationErr, revokeErr := <-rotated, <-revoked
			if revokeErr != nil {
				t.Fatal(revokeErr)
			}
			var failure *auth.ServiceError
			if rotationErr != nil && (!errors.As(rotationErr, &failure) || failure.Code != auth.CodeRefreshRevoked) {
				t.Fatalf("unexpected rotation failure: %v", rotationErr)
			}
			if scope == "member" {
				f.exec(t, "UPDATE family_members SET deleted_at=NULL WHERE user_id=$1", importUser)
			}
			var active int
			if err := f.db.QueryRowContext(f.ctx, `SELECT count(*) FROM refresh_tokens
WHERE session_id=$1 AND revoked_at IS NULL`, old.ID).Scan(&active); err != nil || active != 0 {
				t.Fatalf("active successors=%d: %v", active, err)
			}
			if _, err := authpostgres.NewAccessAuthorizer(f.db).AuthorizeClaims(f.ctx, auth.AccessTokenClaims{
				UserID: importUser, FamilyID: importFamily, SessionID: old.ID,
			}); err == nil {
				t.Fatal("access survived revocation")
			}
		})
	}
}

func TestAccountLogoutDoesNotWaitForUnrelatedTokenWriter(t *testing.T) {
	f := newImportPostgresFixture(t)
	tx, err := f.db.BeginTx(f.ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(f.ctx, "LOCK TABLE refresh_tokens IN ROW EXCLUSIVE MODE"); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(f.ctx, 3*time.Second)
	defer cancel()
	if err := authpostgres.NewRefreshTokenRepository(f.db).RevokeUser(ctx, importUser); err != nil {
		t.Fatalf("other writers must not prevent account logout: %v", err)
	}
}

func TestSharedPostgresLimitAndExpiry(t *testing.T) {
	f := newImportPostgresFixture(t)
	newInstance := func() *httpapi.RateLimits {
		t.Helper()
		l, err := httpapi.NewRateLimits(f.db, "")
		if err != nil {
			t.Fatal(err)
		}
		return l
	}
	a, b := newInstance(), newInstance()
	for i := 0; i < 30; i++ {
		if i%2 == 0 {
			a, b = b, a
		}
		if wait, err := a.RefreshRetryAfter(f.ctx, importUser, importDevice, time.Now()); err != nil || wait != 0 {
			t.Fatalf("early limit: %d %v", wait, err)
		}
	}
	restarted := newInstance()
	if wait, err := restarted.RefreshRetryAfter(f.ctx, importUser, importDevice, time.Now()); err != nil || wait < 1 {
		t.Fatalf("shared budget lost after restart: %d %v", wait, err)
	}
	if wait, err := b.RefreshRetryAfter(f.ctx, importUser, importSecondDevice, time.Now()); err != nil || wait != 0 {
		t.Fatalf("different device denied: %d %v", wait, err)
	}
	f.exec(t, "UPDATE api_rate_windows SET expires_at=now()-interval '1 minute'")
	if err := a.Cleanup(f.ctx); err != nil {
		t.Fatal(err)
	}
	var rows int
	if err := f.db.QueryRowContext(f.ctx, "SELECT count(*) FROM api_rate_windows").Scan(&rows); err != nil || rows != 0 {
		t.Fatalf("expired windows=%d err=%v", rows, err)
	}
	if wait, err := b.RefreshRetryAfter(f.ctx, importUser, importDevice, time.Now()); err != nil || wait != 0 {
		t.Fatalf("expired window retained: %d %v", wait, err)
	}
}
