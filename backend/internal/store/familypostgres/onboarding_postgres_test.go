package familypostgres

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/family"
	"github.com/momobox/backend/internal/store/authpostgres"
)

type onboardingClock struct{}

func (onboardingClock) Now() time.Time { return time.Now().UTC() }

func TestPostgresFirstHouseholdAndInvitedRegistration(t *testing.T) {
	dsn := strings.TrimSpace(os.Getenv("MOMO_TEST_DATABASE_URL"))
	if dsn == "" {
		t.Skip("MOMO_TEST_DATABASE_URL unset")
	}
	var entropy [10]byte
	if _, err := rand.Read(entropy[:]); err != nil {
		t.Fatal(err)
	}
	schema := "momobox_onboarding_" + hex.EncodeToString(entropy[:])
	config, err := pgx.ParseConfig(dsn)
	if err != nil {
		t.Fatal("invalid test DSN")
	}
	if config.RuntimeParams == nil {
		config.RuntimeParams = map[string]string{}
	}
	config.RuntimeParams["search_path"] = schema
	db := stdlib.OpenDB(*config)
	defer db.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	if _, err = db.ExecContext(ctx, "CREATE SCHEMA "+schema); err != nil {
		t.Fatal(err)
	}
	defer func() {
		cleanup, stop := context.WithTimeout(context.Background(), 5*time.Second)
		defer stop()
		if _, err := db.ExecContext(cleanup, "DROP SCHEMA "+schema+" CASCADE"); err != nil {
			t.Error(err)
		}
	}()
	for _, name := range []string{
		"0001_initial_schema.sql", "0014_ha_account_permissions.sql", "0015_session_revocation.sql",
		"0016_session_scope_and_limits.sql", "0017_ha_floor_access.sql", "0019_family_join_requests.sql",
	} {
		raw, err := os.ReadFile("../../../migrations/" + name)
		if err != nil {
			t.Fatal(err)
		}
		migration := strings.ReplaceAll(string(raw), "SET LOCAL search_path = public;", "SET LOCAL search_path = "+schema+";")
		migration = strings.ReplaceAll(migration, "CREATE EXTENSION IF NOT EXISTS pgcrypto;", "")
		if _, err := db.ExecContext(ctx, migration); err != nil {
			t.Fatalf("apply %s: %v", name, err)
		}
	}
	if _, err = db.ExecContext(ctx, "ALTER TABLE families ADD COLUMN time_zone TEXT NOT NULL DEFAULT 'Asia/Shanghai'"); err != nil {
		t.Fatal(err)
	}
	users := authpostgres.NewUserRepository(db)
	const owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
	const second = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
	first := auth.StoredUser{User: auth.User{ID: owner, Email: "owner@example.test", Nickname: "owner"}, PasswordHash: "fixture"}
	other := auth.StoredUser{User: auth.User{ID: second, Email: "second@example.test", Nickname: "second"}, PasswordHash: "fixture"}
	if err = users.CreateFirst(ctx, first); err != nil {
		t.Fatal(err)
	}
	if err = users.CreateFirst(ctx, other); err == nil {
		t.Fatal("second uninvited registration accepted")
	}
	repository := NewRepository(db)
	var wg sync.WaitGroup
	results := make(chan family.FamilyResponse, 2)
	failures := make(chan error, 2)
	for _, id := range []string{"cccccccc-cccc-4ccc-8ccc-cccccccccccc", "dddddddd-dddd-4ddd-8ddd-dddddddddddd"} {
		wg.Add(1)
		go func(id string) {
			defer wg.Done()
			now := time.Now().UTC()
			result, err := repository.InitializeFirst(ctx,
				family.Family{ID: id, Name: "Home", TimeZone: "Asia/Shanghai", CreatedAt: now}, family.Membership{FamilyID: id, UserID: owner, Role: family.RoleOwner, JoinedAt: now})
			if err != nil {
				failures <- err
			} else {
				results <- result
			}
		}(id)
	}
	wg.Wait()
	close(results)
	close(failures)
	for err := range failures {
		t.Fatal(err)
	}
	familyID := ""
	for result := range results {
		if familyID != "" && familyID != result.Family.ID {
			t.Fatal("concurrent setup created two families")
		}
		familyID = result.Family.ID
	}
	if familyID == "" {
		t.Fatal("no family initialized")
	}
	if err = users.Create(ctx, other); err != nil {
		t.Fatal(err)
	}
	if _, err = repository.InitializeFirst(ctx, family.Family{ID: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", Name: "Second", TimeZone: "Asia/Shanghai", CreatedAt: time.Now()}, family.Membership{UserID: second, Role: family.RoleOwner}); err == nil {
		t.Fatal("existing household joined without invite")
	}
	pepper := []byte("test-refresh-pepper-long-enough-only-for-fixtures")
	invitePepper := sha256.Sum256(append([]byte("momobox/family-invite/v1\x00"), pepper...))
	code := "fixture-invite-code"
	hash := family.InviteCodeHasher{Pepper: invitePepper[:]}.Hash(code)
	if err = repository.Create(ctx, family.Invite{ID: "ffffffff-ffff-4fff-8fff-ffffffffffff", FamilyID: familyID, CodeHash: hash, ExpiresAt: time.Now().Add(time.Hour), MaxUses: 4, CreatedBy: owner, CreatedAt: time.Now()}); err != nil {
		t.Fatal(err)
	}
	repos := authpostgres.NewRepositories(db)
	issuer := auth.HMACJWTIssuer{Secret: []byte("test-jwt-secret-32-byte-fixture-only"), AccessTTL: time.Minute}
	service, err := auth.NewService(repos.Users, repos.RefreshTokens, repository, repos.Devices, auth.BcryptPasswordHasher{},
		issuer, auth.SecureRandomTokenSource{}, auth.SecureIDGenerator{}, onboardingClock{},
		auth.ServiceConfig{RegistrationMode: auth.RegistrationFirstSetup, AccessTokenTTL: time.Minute, RefreshTokenTTL: time.Hour, RefreshPepper: pepper})
	if err != nil {
		t.Fatal(err)
	}
	request := auth.RegisterRequest{Email: "invited@example.test", Nickname: "member", Password: "safe-fixture-password", InviteCode: code}
	response, err := service.Register(ctx, request)
	if err != nil {
		t.Fatal(err)
	}
	applicant := response.User.ID
	pending, err := repository.LatestJoinRequest(ctx, applicant)
	if err != nil || pending.Status != family.JoinPending || pending.FamilyID != familyID || pending.Applicant.ID != applicant {
		t.Fatalf("missing pending request: %+v %v", pending, err)
	}
	if _, active, err := repository.CurrentUserMembership(ctx, applicant); err != nil || active {
		t.Fatalf("unapproved registration got a family: %v", err)
	}
	if members, err := repository.List(ctx, familyID); err != nil || len(members) != 1 {
		t.Fatalf("applicant became a member: %v %v", members, err)
	}
	otherHome := family.Family{ID: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", Name: "Other", TimeZone: "Asia/Shanghai", CreatedAt: time.Now()}
	otherOwner := family.Membership{FamilyID: otherHome.ID, UserID: applicant, Role: family.RoleOwner, JoinedAt: time.Now()}
	var forbidden *family.ServiceError
	if _, err := repository.InitializeFirst(ctx, otherHome, otherOwner); !errors.As(err, &forbidden) || forbidden.Code != family.CodeForbidden {
		t.Fatalf("pending applicant bypassed approval via initialization: %v", err)
	}
	if err := repository.CreateWithOwner(ctx, otherHome, otherOwner); !errors.As(err, &forbidden) || forbidden.Code != family.CodeForbidden {
		t.Fatalf("pending applicant bypassed approval via legacy creation: %v", err)
	}
	unscoped, err := issuer.Verify(response.AccessToken, time.Now())
	if err != nil || unscoped.FamilyID != "" || unscoped.Role != "" || unscoped.DeviceID != "" {
		t.Fatalf("pending session was scoped: %v", err)
	}
	access := authpostgres.NewAccessAuthorizer(db)
	if _, err := access.AuthorizeClaims(ctx, unscoped); err != nil {
		t.Fatalf("pending account cannot poll: %v", err)
	}
	if _, err := repository.ListJoinRequests(ctx, familyID, applicant); err == nil {
		t.Fatal("pending applicant listed other requests")
	}
	if _, err := repository.ReviewJoinRequest(ctx, familyID, applicant, pending.ID, true, time.Now()); err == nil {
		t.Fatal("pending applicant approved own request")
	}
	if _, err = service.Register(ctx, request); err == nil {
		t.Fatal("duplicate email accepted")
	}
	// A duplicate token hash fails at the last write, after the user, use
	// counter and request were written. All three must roll back.
	rollbackUser := auth.StoredUser{User: auth.User{
		ID: "77777777-7777-4777-8777-777777777777", Email: "rollback@example.test", Nickname: "rollback",
	}, PasswordHash: "fixture"}
	duplicate := auth.RefreshTokenRecord{
		ID: "88888888-8888-4888-8888-888888888888", UserID: rollbackUser.ID,
		TokenHash: auth.HMACRefreshTokenHasher{Pepper: pepper}.Hash(response.RefreshToken),
		CreatedAt: time.Now(), ExpiresAt: time.Now().Add(time.Hour),
	}
	var tokenConflict *auth.ServiceError
	if err := repository.CreateInvited(ctx, rollbackUser, hash, duplicate); !errors.As(err, &tokenConflict) || tokenConflict.Code != auth.CodeConflict {
		t.Fatalf("expected session conflict, got %v", err)
	}
	var orphan bool
	if err := db.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM users WHERE id = $1)", rollbackUser.ID).Scan(&orphan); err != nil || orphan {
		t.Fatalf("failed session left an applicant: %v", err)
	}
	var used int
	if err = db.QueryRowContext(ctx, "SELECT used_count FROM family_invites").Scan(&used); err != nil || used != 1 {
		t.Fatalf("failed registration consumed invite: %d %v", used, err)
	}
	request.Email = "invalid@example.test"
	request.InviteCode = "unknown-invite"
	if _, err = service.Register(ctx, request); err == nil {
		t.Fatal("unknown invite accepted")
	}
	var count int
	if err = db.QueryRowContext(ctx, "SELECT count(*) FROM users WHERE email='invalid@example.test'").Scan(&count); err != nil || count != 0 {
		t.Fatal("failed invitation left an orphan user")
	}
	if reviewed, err := repository.ReviewJoinRequest(ctx, familyID, owner, pending.ID, true, time.Now()); err != nil ||
		reviewed.Status != family.JoinApproved || reviewed.ReviewedBy != owner || reviewed.ReviewedAt == nil {
		t.Fatalf("owner approval failed: %+v %v", reviewed, err)
	}
	if _, err := access.AuthorizeClaims(ctx, unscoped); err == nil {
		t.Fatal("old unscoped token remained usable after approval")
	}
	session, err := service.Refresh(ctx, auth.RefreshRequest{RefreshToken: response.RefreshToken})
	if err != nil {
		t.Fatal(err)
	}
	claims, err := issuer.Verify(session.AccessToken, time.Now())
	if err != nil || claims.FamilyID != familyID || claims.Role != "member" {
		t.Fatalf("refresh did not activate approved membership: %v", err)
	}
	if err := repository.SetMemberRole(ctx, familyID, owner, applicant, family.RoleAdmin); err != nil {
		t.Fatal(err)
	}
	if updated, err := access.AuthorizeClaims(ctx, claims); err != nil || updated.Role != "admin" {
		t.Fatalf("new manager role was not applied: %v", err)
	}
	if err := repository.SetMemberRole(ctx, familyID, applicant, owner, family.RoleMember); err == nil {
		t.Fatal("admin demoted owner")
	}
	if err := repository.RemoveMember(ctx, familyID, applicant, applicant); err == nil {
		t.Fatal("admin removed self")
	}
	if err := repository.RemoveMember(ctx, familyID, applicant, owner); err == nil {
		t.Fatal("admin removed owner")
	}

	// Two clients submitting at once cannot consume two uses or create two rows.
	type outcome struct {
		value family.JoinRequest
		err   error
	}
	submitted := make(chan outcome, 2)
	for n := 0; n < 2; n++ {
		go func() {
			value, err := repository.JoinWithInvite(ctx, hash, second, time.Now())
			submitted <- outcome{value, err}
		}()
	}
	a, b := <-submitted, <-submitted
	if a.err != nil || b.err != nil || a.value.ID == "" || a.value.ID != b.value.ID || a.value.Status != family.JoinPending {
		t.Fatalf("concurrent applications: %+v %+v", a, b)
	}
	if queue, err := repository.ListJoinRequests(ctx, familyID, applicant); err != nil || len(queue) != 1 || queue[0].Applicant.ID != second {
		t.Fatalf("manager queue: %+v %v", queue, err)
	}
	if rejected, err := repository.ReviewJoinRequest(ctx, familyID, applicant, a.value.ID, false, time.Now()); err != nil || rejected.Status != family.JoinRejected {
		t.Fatalf("manager rejection: %+v %v", rejected, err)
	}
	if _, active, err := repository.CurrentUserMembership(ctx, second); err != nil || active {
		t.Fatalf("rejected applicant got a family: %v", err)
	}
	retry, err := repository.JoinWithInvite(ctx, hash, second, time.Now())
	if err != nil || retry.ID == a.value.ID || retry.Status != family.JoinPending {
		t.Fatalf("retry failed: %+v %v", retry, err)
	}
	// Owner and administrator race. Only one review can commit.
	reviews := make(chan outcome, 2)
	for _, actor := range []string{owner, applicant} {
		go func(id string) {
			value, err := repository.ReviewJoinRequest(ctx, familyID, id, retry.ID, true, time.Now())
			reviews <- outcome{value, err}
		}(actor)
	}
	winner, loser := <-reviews, <-reviews
	if winner.err != nil {
		winner, loser = loser, winner
	}
	var conflict *family.ServiceError
	if winner.err != nil || winner.value.Status != family.JoinApproved || !errors.As(loser.err, &conflict) || conflict.Code != family.CodeConflict {
		t.Fatalf("concurrent approvals: %+v %+v", winner, loser)
	}
	if _, err := repository.ReviewJoinRequest(ctx, familyID, owner, retry.ID, false, time.Now()); err == nil {
		t.Fatal("late rejection overwrote approval")
	}
	if err := repository.SetMemberRole(ctx, familyID, applicant, second, family.RoleAdmin); err == nil {
		t.Fatal("admin appointed another admin")
	}
	if err := repository.SetMemberRole(ctx, familyID, owner, second, family.RoleAdmin); err != nil {
		t.Fatal(err)
	}
	if err := repository.RemoveMember(ctx, familyID, applicant, second); err == nil {
		t.Fatal("admin removed another admin")
	}
	if err := repository.SetMemberRole(ctx, familyID, owner, second, family.RoleMember); err != nil {
		t.Fatal(err)
	}
	if _, err := repository.ListJoinRequests(ctx, familyID, second); err == nil {
		t.Fatal("demoted admin retained review access")
	}

	const phone = "11111111-1111-4111-8111-111111111111"
	const blocked = "22222222-2222-4222-8222-222222222222"
	for _, id := range []string{phone, blocked} {
		if err := repos.Devices.UpsertDevice(ctx, auth.DeviceRecord{ID: id, UserID: applicant, FamilyID: familyID, DeviceName: "phone", Platform: "ios", CreatedAt: time.Now()}); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := db.ExecContext(ctx, "UPDATE sync_devices SET revoked_at = now() WHERE id = $1", blocked); err != nil {
		t.Fatal(err)
	}
	var integration string
	if err := db.QueryRowContext(ctx, `INSERT INTO ha_integrations(family_id, name, base_url, access_token_ciphertext, created_by_user_id)
VALUES ($1, 'Home', 'http://ha.local', 'fixture', $2) RETURNING id::text`, familyID, owner).Scan(&integration); err != nil {
		t.Fatal(err)
	}
	if _, err := db.ExecContext(ctx, `INSERT INTO ha_floor_access(family_id, integration_id, user_id) VALUES ($1, $2, $3)`, familyID, integration, applicant); err != nil {
		t.Fatal(err)
	}
	if _, err := db.ExecContext(ctx, `WITH entity AS (
    INSERT INTO ha_entities(family_id, integration_id, entity_id, domain, name)
    VALUES ($1, $2, 'light.room', 'light', 'Room') RETURNING id
)
INSERT INTO ha_entity_permissions(family_id, entity_id, role, user_id, can_view)
SELECT $1, id, 'admin', $3, true FROM entity`, familyID, integration, applicant); err != nil {
		t.Fatal(err)
	}
	if err := repository.RemoveMember(ctx, familyID, applicant, second); err != nil {
		t.Fatalf("authorized admin removal: %v", err)
	}
	if latest, err := repository.LatestJoinRequest(ctx, second); err != nil || latest.ID != "" {
		t.Fatalf("removal exposed a superseded rejection: %+v %v", latest, err)
	}
	if err := repository.RemoveMember(ctx, familyID, owner, applicant); err != nil {
		t.Fatalf("owner removal of admin: %v", err)
	}
	if _, err := access.AuthorizeClaims(ctx, claims); err == nil {
		t.Fatal("old session remained authorized")
	}
	if _, err := service.Refresh(ctx, auth.RefreshRequest{RefreshToken: session.RefreshToken}); err == nil {
		t.Fatal("removed member refreshed old session")
	}
	if latest, err := repository.LatestJoinRequest(ctx, applicant); err != nil || latest.ID != "" {
		t.Fatalf("removed member still sees prior approval: %+v %v", latest, err)
	}
	for _, query := range []string{
		"SELECT count(*) FROM users WHERE id = $1 AND current_family_id IS NOT NULL",
		"SELECT count(*) FROM sync_devices WHERE user_id = $1 AND revoked_at IS NULL",
		"SELECT count(*) FROM refresh_tokens WHERE user_id = $1 AND revoked_at IS NULL",
		"SELECT count(*) FROM ha_entity_permissions WHERE user_id = $1 AND deleted_at IS NULL",
		"SELECT count(*) FROM ha_floor_access WHERE user_id = $1",
	} {
		if err := db.QueryRowContext(ctx, query, applicant).Scan(&count); err != nil || count != 0 {
			t.Fatalf("stale access after removal: %s: %d %v", query, count, err)
		}
	}
	last, err := repository.JoinWithInvite(ctx, hash, applicant, time.Now())
	if err != nil || last.Status != family.JoinPending {
		t.Fatalf("removed user could not reapply: %v", err)
	}
	if again, err := repository.JoinWithInvite(ctx, hash, applicant, time.Now()); err != nil || again.ID != last.ID {
		t.Fatalf("retry after last use did not return pending request: %v", err)
	}
	if err := db.QueryRowContext(ctx, "SELECT used_count FROM family_invites").Scan(&used); err != nil || used != 4 {
		t.Fatalf("incorrect application count: %d %v", used, err)
	}
	var exhausted *family.ServiceError
	if _, err := repository.JoinWithInvite(ctx, hash, second, time.Now()); !errors.As(err, &exhausted) || exhausted.Code != family.CodeInviteExhausted {
		t.Fatalf("exhausted code accepted a new applicant: %v", err)
	}
	if _, err := repository.ReviewJoinRequest(ctx, familyID, owner, last.ID, true, time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, member, err := repository.FindCurrentForUser(ctx, applicant); err != nil || member.Role != family.RoleMember {
		t.Fatalf("re-entry restored admin privileges: %v", err)
	}
	if devices, err := repos.SyncDevices.ListByUser(ctx, familyID, applicant); err != nil || len(devices) != 1 || devices[0].ID != blocked || devices[0].RevokedAt == nil {
		t.Fatalf("device retirement lost explicit revocation: %+v %v", devices, err)
	}
}
