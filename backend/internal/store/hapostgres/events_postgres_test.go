package hapostgres

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/momobox/backend/internal/homeassistant"
	"github.com/momobox/backend/internal/platform"
)

func TestHAEventPersistencePostgres(t *testing.T) {
	dsn := strings.TrimSpace(os.Getenv("MOMO_TEST_DATABASE_URL"))
	if dsn == "" {
		t.Skip("MOMO_TEST_DATABASE_URL unset")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	config, err := pgx.ParseConfig(dsn)
	if err != nil {
		t.Fatal("invalid explicit PostgreSQL test configuration")
	}
	admin := stdlib.OpenDB(*config)
	defer admin.Close()
	var entropy [8]byte
	if _, err := rand.Read(entropy[:]); err != nil {
		t.Fatal(err)
	}
	database := "momobox_ha_events_" + hex.EncodeToString(entropy[:])
	if _, err := admin.ExecContext(ctx, "CREATE DATABASE "+database); err != nil {
		t.Fatalf("create isolated test database: %v", err)
	}
	defer func() {
		cleanup, stop := context.WithTimeout(context.Background(), 5*time.Second)
		defer stop()
		if _, err := admin.ExecContext(cleanup, "DROP DATABASE "+database+" WITH (FORCE)"); err != nil {
			t.Errorf("remove isolated test database: %v", err)
		}
	}()
	scoped := config.Copy()
	scoped.Database = database
	runner := platform.SQLMigrationRunner{
		DatabaseURL: "isolated-test-database", Directory: "../../../migrations",
		RequireEmptyBootstrap: true,
		Open:                  func(string) (platform.DB, error) { return platform.SQLDB{DB: stdlib.OpenDB(*scoped)}, nil },
	}
	previousRunner := runner
	previousRunner.Directory = t.TempDir()
	migrations, err := os.ReadDir(runner.Directory)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range migrations {
		name := entry.Name()
		if entry.IsDir() || !strings.HasSuffix(name, ".sql") || name >= "0012_" {
			continue
		}
		contents, err := os.ReadFile(filepath.Join(runner.Directory, name))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(previousRunner.Directory, name), contents, 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := previousRunner.Run(ctx); err != nil {
		t.Fatalf("migrate to 0011: %v", err)
	}
	db := stdlib.OpenDB(*scoped)
	defer db.Close()

	const (
		userID        = "10000000-0000-4000-8000-000000000001"
		memberID      = "10000000-0000-4000-8000-000000000002"
		peerID        = "10000000-0000-4000-8000-000000000003"
		familyID      = "20000000-0000-4000-8000-000000000001"
		integrationID = "30000000-0000-4000-8000-000000000001"
		productID     = "40000000-0000-4000-8000-000000000001"
	)
	if _, err := db.ExecContext(ctx, `
INSERT INTO users (id, email, password_hash, nickname) VALUES
    ('10000000-0000-4000-8000-000000000001', 'ha@example.invalid', 'test-only', 'owner'),
    ('10000000-0000-4000-8000-000000000002', 'first@example.invalid', 'test-only', 'first'),
    ('10000000-0000-4000-8000-000000000003', 'other@example.invalid', 'test-only', 'other');
INSERT INTO families (id, name, time_zone, created_by_user_id) VALUES
    ('20000000-0000-4000-8000-000000000001', 'test family', 'Asia/Shanghai', '10000000-0000-4000-8000-000000000001');
INSERT INTO family_members (family_id, user_id, role) VALUES
    ('20000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-000000000001', 'owner'),
    ('20000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-000000000002', 'member'),
    ('20000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-000000000003', 'member');
INSERT INTO ha_integrations (id, family_id, name, base_url, access_token_ciphertext, created_by_user_id) VALUES
    ('30000000-0000-4000-8000-000000000001', '20000000-0000-4000-8000-000000000001',
     'HA', 'http://ha.test:8123', 'fixture', '10000000-0000-4000-8000-000000000001');
INSERT INTO ha_entities (family_id, integration_id, entity_id, domain, name) VALUES
    ('20000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000001', 'sensor.washer', 'sensor', 'Washer'),
    ('20000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000001', 'select.washer_mode', 'select', 'Washer program'),
    ('20000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000001', 'binary_sensor.door', 'binary_sensor', 'Door'),
    ('20000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000001', 'binary_sensor.other', 'binary_sensor', 'Other'),
    ('20000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000001', 'climate.room', 'climate', 'AC'),
    ('20000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000001', 'media_player.tv', 'media_player', 'TV');
INSERT INTO products (id, family_id, name) VALUES
    ('40000000-0000-4000-8000-000000000001', '20000000-0000-4000-8000-000000000001', 'Laundry capsules');
INSERT INTO product_batches (family_id, product_id, quantity, initial_quantity) VALUES
    ('20000000-0000-4000-8000-000000000001', '40000000-0000-4000-8000-000000000001', 3, 3);
`); err != nil {
		t.Fatal(err)
	}
	var originalGrantID string
	if err := db.QueryRowContext(ctx, `
INSERT INTO ha_entity_permissions (family_id, entity_id, role, can_view, can_control, allowed_commands)
SELECT family_id, id, 'member', true, true, ARRAY['turn_on'] FROM ha_entities
WHERE family_id = $1 AND entity_id = 'climate.room' RETURNING id::text`, familyID).Scan(&originalGrantID); err != nil {
		t.Fatalf("seed role permission at 0011: %v", err)
	}
	audit := NewAuditRepository(db)
	const originalRequestID = "50000000-0000-4000-8000-000000000000"
	if err := audit.Append(ctx, homeassistant.CommandAuditLog{
		FamilyID: familyID, IntegrationID: integrationID, EntityID: "climate.room",
		RequestedBy: userID, RequestID: originalRequestID, Command: homeassistant.CommandTurnOn,
		SafeParametersSummary: map[string]any{}, Result: homeassistant.AuditSucceeded,
		CreatedAt: time.Now().UTC(),
	}); err != nil {
		t.Fatalf("seed audit row at 0011: %v", err)
	}
	if err := runner.Run(ctx); err != nil {
		t.Fatalf("upgrade from 0011: %v", err)
	}
	if err := platform.CheckMigrationSchema(ctx, runner.Directory, func(ctx context.Context) ([]platform.MigrationRecord, error) {
		return platform.ReadMigrationSchema(ctx, db)
	}); err != nil {
		t.Fatalf("check upgraded migration ledger: %v", err)
	}
	t.Run("floor access is per account and independent of device grants", func(t *testing.T) {
		store := NewPermissionRepository(db)
		owner := homeassistant.Actor{FamilyID: familyID, UserID: userID, Role: homeassistant.RoleOwner}
		peer := homeassistant.Actor{FamilyID: familyID, UserID: peerID, Role: homeassistant.RoleMember}
		for _, view := range []bool{true, true, false} {
			if err := store.SetFloorAccess(ctx, owner, integrationID, homeassistant.FloorGrant{UserID: memberID, View: &view}); err != nil {
				t.Fatal(err)
			}
			readers, err := store.FloorUsers(ctx, owner, integrationID)
			if err != nil || (view && (len(readers) != 1 || readers[0] != memberID)) || (!view && len(readers) != 0) {
				t.Fatalf("floor access %v: %v %v", view, readers, err)
			}
			if other, err := store.FloorUsers(ctx, peer, integrationID); err != nil || len(other) != 0 {
				t.Fatal("unrelated member saw floor grants", err)
			}
		}
	})
	t.Run("floor sharing rechecks the manager at write time", func(t *testing.T) {
		store := NewPermissionRepository(db)
		owner := homeassistant.Actor{FamilyID: familyID, UserID: userID, Role: homeassistant.RoleOwner}
		manager := homeassistant.Actor{FamilyID: familyID, UserID: memberID, Role: homeassistant.RoleAdmin}
		set := func(actor homeassistant.Actor, target string, view bool) error {
			return store.SetFloorAccess(ctx, actor, integrationID, homeassistant.FloorGrant{UserID: target, View: &view})
		}
		setRole := func(role string) {
			t.Helper()
			if _, err := db.ExecContext(ctx, "UPDATE family_members SET role=$3 WHERE family_id=$1 AND user_id=$2", familyID, memberID, role); err != nil {
				t.Fatal(err)
			}
		}
		setRole("admin")
		defer setRole("member")
		if err := set(owner, memberID, true); err != nil {
			t.Fatal(err)
		}
		if err := set(manager, peerID, true); err != nil {
			t.Fatal(err)
		}
		if err := set(owner, memberID, false); err != nil {
			t.Fatal(err)
		}
		if err := set(manager, peerID, false); err == nil {
			t.Fatal("revoked administrator removed an existing reader")
		}
		if readers, err := store.FloorUsers(ctx, owner, integrationID); err != nil || len(readers) != 1 || readers[0] != peerID {
			t.Fatalf("reader changed after rejected revocation: %v %v", readers, err)
		}
		if err := set(owner, peerID, false); err != nil {
			t.Fatal(err)
		}
		if err := set(manager, peerID, true); err == nil {
			t.Fatal("revoked administrator added a reader")
		}
		stale := manager
		stale.Role = homeassistant.RoleOwner
		if _, err := store.FloorUsers(ctx, stale, integrationID); err == nil {
			t.Fatal("former owner retained implicit floor access")
		}
		if err := set(stale, peerID, true); err == nil {
			t.Fatal("stale owner role authorized a reader")
		}
		if readers, err := store.FloorUsers(ctx, owner, integrationID); err != nil || len(readers) != 0 {
			t.Fatalf("unexpected readers after rejected grant: %v %v", readers, err)
		}
	})
	var inherited int
	if err := db.QueryRowContext(ctx, `
SELECT count(*) FROM ha_entity_permissions p
JOIN ha_effective_permissions e USING (family_id, entity_id, role)
WHERE p.id = $1 AND p.user_id IS NULL AND p.deleted_at IS NULL AND p.role = 'member'
  AND e.user_id IN ($2, $3) AND e.override_user_id IS NULL
  AND e.can_view AND e.can_control AND e.allowed_commands = ARRAY['turn_on']`,
		originalGrantID, memberID, peerID).Scan(&inherited); err != nil || inherited != 2 {
		t.Fatalf("original role grant after upgrade: inheriting members=%d err=%v", inherited, err)
	}
	var command, result string
	if err := db.QueryRowContext(ctx, `SELECT command, result FROM ha_command_logs WHERE request_id = $1`, originalRequestID).Scan(&command, &result); err != nil || command != "turn_on" || result != "succeeded" {
		t.Fatalf("audit row after upgrade: command=%s result=%s err=%v", command, result, err)
	}
	t.Run("assistant grants use one reviewed snapshot", func(t *testing.T) {
		if _, err := db.ExecContext(ctx, `
UPDATE ha_entities SET current_attributes = jsonb_build_object('source',jsonb_build_object('registry_id',entity_id))
WHERE family_id=$1 AND entity_id IN ('sensor.washer','select.washer_mode')`, familyID); err != nil {
			t.Fatal(err)
		}
		store := NewPermissionRepository(db)
		actor := homeassistant.Actor{FamilyID: familyID, UserID: userID, Role: homeassistant.RoleOwner}
		req := homeassistant.GrantRequest{Operation: "preview", IntegrationID: integrationID, UserID: memberID}
		review, err := store.ReviewGrants(ctx, actor, req)
		if err != nil || len(review.Features) != 2 || review.Target == nil || review.Target.UserID != memberID {
			t.Fatalf("review = %+v %v", review, err)
		}
		req.Operation, req.Revision, req.Access = "apply", review.Revision, "view"
		req.IDs = []string{review.Features[0].ID, review.Features[1].ID}
		manual := homeassistant.EntityPermission{FamilyID: familyID, IntegrationID: integrationID,
			EntityID: review.Features[1].EntityID, EntityRowID: req.IDs[1], Role: homeassistant.RoleMember, UserID: memberID, CanView: true}
		if err := store.Upsert(ctx, manual); err != nil {
			t.Fatal(err)
		}
		if _, err := store.ReviewGrants(ctx, actor, req); err == nil {
			t.Fatal("accepted a stale account snapshot")
		}
		if _, err := store.Get(ctx, familyID, integrationID, review.Features[0].EntityID, homeassistant.RoleMember, memberID); err == nil {
			t.Fatal("partial grant after stale review")
		}
		preview, err := store.ReviewGrants(ctx, actor, homeassistant.GrantRequest{
			Operation: "preview", IntegrationID: integrationID, UserID: memberID,
		})
		if err != nil {
			t.Fatal(err)
		}
		req.Revision, req.IDs = preview.Revision, req.IDs[:1]
		if result, err := store.ReviewGrants(ctx, actor, req); err != nil || result.Applied != 1 {
			t.Fatalf("apply = %+v %v", result, err)
		}
		if _, err := store.ReviewGrants(ctx, actor, req); err == nil {
			t.Fatal("replayed review")
		}
		get := func(id string) (homeassistant.EntityPermission, error) {
			return store.Get(ctx, familyID, integrationID, review.Features[0].EntityID, homeassistant.RoleMember, id)
		}
		if p, err := get(memberID); err != nil || !p.CanView || p.UserID != memberID {
			t.Fatalf("missing personal grant: %+v %v", p, err)
		}
		if _, err := get(peerID); err == nil {
			t.Fatal("permission leaked to another member")
		}
		outside := homeassistant.GrantRequest{Operation: "preview", IntegrationID: integrationID, UserID: productID}
		if _, err := store.ReviewGrants(ctx, actor, outside); err == nil {
			t.Fatal("review for a non-member succeeded")
		}
		shared := manual
		shared.UserID, shared.EntityID, shared.EntityRowID = "", review.Features[0].EntityID, req.IDs[0]
		if err := store.Upsert(ctx, shared); err != nil {
			t.Fatal(err)
		}
		deny := shared
		deny.UserID, deny.CanView = peerID, false
		if err := store.Upsert(ctx, deny); err != nil {
			t.Fatal(err)
		}
		if p, err := get(peerID); err != nil || p.CanView || p.UserID != peerID {
			t.Fatalf("explicit deny lost to shared grant: %+v %v", p, err)
		}
		for _, change := range []string{"deleted_at=now()", "deleted_at=NULL, joined_at=now()", "role='admin'", "role='member'"} {
			if _, err := db.ExecContext(ctx, "UPDATE family_members SET "+change+" WHERE family_id=$1 AND user_id=$2", familyID, memberID); err != nil {
				t.Fatal(err)
			}
			if p, err := get(memberID); err == nil && p.UserID != "" {
				t.Fatal("retired personal grant was reused")
			}
		}
		if p, err := get(memberID); err != nil || p.UserID != "" || !p.CanView {
			t.Fatalf("role default missing after rejoin: %+v %v", p, err)
		}
	})

	t.Run("manual climate and volume commands persist audit records", func(t *testing.T) {
		for _, item := range []struct {
			id, entity string
			command    homeassistant.Command
			parameters map[string]any
		}{
			{"50000000-0000-4000-8000-000000000001", "climate.room", homeassistant.CommandSetFanMode, map[string]any{"fan_mode": "Low Noise"}},
			{"50000000-0000-4000-8000-000000000002", "media_player.tv", homeassistant.CommandVolumeUp, map[string]any{}},
			{"50000000-0000-4000-8000-000000000003", "media_player.tv", homeassistant.CommandVolumeDown, map[string]any{}},
			{"50000000-0000-4000-8000-000000000004", "media_player.tv", homeassistant.CommandVolumeMute, map[string]any{"is_volume_muted": false}},
		} {
			if err := audit.Append(ctx, homeassistant.CommandAuditLog{
				FamilyID: familyID, IntegrationID: integrationID, EntityID: item.entity,
				RequestedBy: userID, RequestID: item.id, Command: item.command,
				SafeParametersSummary: item.parameters, Result: homeassistant.AuditSucceeded,
				CreatedAt: time.Now().UTC(),
			}); err != nil {
				t.Fatalf("audit %s: %v", item.command, err)
			}
		}
		var muted bool
		if err := db.QueryRowContext(ctx, `
SELECT (safe_parameters_summary->>'is_volume_muted')::bool
FROM ha_command_logs WHERE command = 'volume_mute'`).Scan(&muted); err != nil || muted {
			t.Fatalf("unmute receipt = %v, %v", muted, err)
		}
	})
	automation := NewAutomationRepository(db)
	group, err := automation.SaveConsumableGroup(ctx, homeassistant.ConsumableGroup{
		FamilyID: familyID, CreatedByUserID: userID, Name: "Capsules", CreatedAt: time.Now(),
		Items: []homeassistant.ConsumableGroupItem{{ProductID: productID, Quantity: 1, Unit: homeassistant.UnitCapsule}},
	})
	if err != nil {
		t.Fatal(err)
	}
	recipe, err := automation.SaveConsumableRecipe(ctx, homeassistant.ConsumableRecipe{
		FamilyID: familyID, CreatedByUserID: userID, Name: "Normal wash", CreatedAt: time.Now(),
		Groups: []homeassistant.ConsumableRecipeGroup{{GroupID: group.ID, Quantity: 1, Unit: homeassistant.UnitCycle}},
	})
	if err != nil {
		t.Fatal(err)
	}
	rule, err := automation.SaveLinkageRule(ctx, homeassistant.LinkageRule{
		FamilyID: familyID, CreatedByUserID: userID, IntegrationID: integrationID, Name: "Washer",
		EntityID: "sensor.washer", ApplianceDomain: "sensor", RecipeID: recipe.ID,
		StartState: "running", CompleteState: "completed", Enabled: true, RequiresConfirmation: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	events := NewEventRepository(db)
	doors := []homeassistant.NightDoor{{IntegrationID: integrationID, EntityID: "binary_sensor.door"}}
	targets, err := events.ListEventTargets(ctx, doors)
	if err != nil || len(targets) != 2 || targets[0].EntityID != doors[0].EntityID ||
		targets[0].TimeZone != "Asia/Shanghai" || targets[1].LinkageRuleID != rule.ID {
		t.Fatalf("wrong selected targets: %#v %v", targets, err)
	}
	start := time.Now().UTC().Add(time.Second)
	for i := 0; i < 2; i++ {
		claimed, err := NewEventRepository(db).ClaimDoorOpening(ctx, targets[0], start)
		if err != nil || claimed != (i == 0) {
			t.Fatalf("door event claim = %v %v", claimed, err)
		}
	}
	t.Run("daily observations and maintenance honor visibility and replay", func(t *testing.T) {
		if _, err := db.ExecContext(ctx, `
INSERT INTO ha_entity_permissions(family_id,entity_id,role,can_view)
SELECT family_id,id,'owner',true FROM ha_entities WHERE family_id=$1`, familyID); err != nil {
			t.Fatal(err)
		}
		policy := homeassistant.ObservationRule{
			IntegrationID: integrationID, EntityID: "sensor.washer", Kind: "cycle",
			StartState: "running", EndState: "completed", CycleLimit: 1,
		}
		saved, err := events.SaveObservationRule(ctx, familyID, userID, policy)
		if err != nil || !saved {
			t.Fatalf("save observation rule: %v", err)
		}
		if _, err := db.ExecContext(ctx, `
UPDATE ha_observation_rules SET recorded_from=now()-interval '1 day', maintained_at=now()-interval '1 day'
WHERE family_id=$1`, familyID); err != nil {
			t.Fatal(err)
		}
		observed := time.Now().UTC().Add(-time.Second)
		change := homeassistant.StateTransition{
			EntityID: "sensor.washer", From: "running", To: "completed",
			ChangedFrom: observed.Add(-time.Minute), ChangedAt: observed,
		}
		for i := 0; i < 2; i++ {
			if err := events.RecordTransition(ctx, targets[1], change, true); err != nil {
				t.Fatal(err)
			}
		}
		zone, err := time.LoadLocation("Asia/Shanghai")
		if err != nil {
			t.Fatal(err)
		}
		day := observed.In(zone).Format(time.DateOnly)
		result, err := events.ObservationReport(ctx, familyID, userID, day)
		if err != nil || len(result.Events) != 1 || result.Events[0].Count != 1 ||
			len(result.Maintenance) != 1 || !result.Maintenance[0].Due {
			t.Fatalf("wrong daily report or cycle total: %#v %v", result, err)
		}
		grant := homeassistant.EntityPermission{FamilyID: familyID, IntegrationID: integrationID,
			EntityID: "sensor.washer", Role: homeassistant.RoleMember, UserID: memberID, CanView: true}
		if err := NewPermissionRepository(db).Upsert(ctx, grant); err != nil {
			t.Fatal(err)
		}
		visible, err := events.ObservationReport(ctx, familyID, memberID, day)
		if err != nil || len(visible.Events) != 1 || len(visible.Maintenance) != 1 {
			t.Fatalf("personal grant missing from report: %#v %v", visible, err)
		}
		hidden, err := events.ObservationReport(ctx, familyID, peerID, day)
		if err != nil || len(hidden.Events) > 0 || len(hidden.Maintenance) > 0 {
			t.Fatalf("invisible HA entity in report: %#v %v", hidden, err)
		}
		completion := homeassistant.MaintenanceRequest{IntegrationID: integrationID, EntityID: "sensor.washer"}
		for i := 0; i < 2; i++ {
			saved, err := events.CompleteMaintenance(ctx, familyID, userID, completion, productID)
			if err != nil || !saved {
				t.Fatalf("save or retry maintenance: %v", err)
			}
		}
		after, err := events.ObservationReport(ctx, familyID, userID, day)
		if err != nil || len(after.Maintenance) != 1 || after.Maintenance[0].Due || after.Maintenance[0].Cycles != 0 {
			t.Fatalf("maintenance did not reset cycles: %#v %v", after, err)
		}
		if _, err := db.ExecContext(ctx, `
UPDATE ha_observation_rules SET recorded_from=now()-interval '10 days', maintained_at=now()-interval '5 days'
WHERE family_id=$1`, familyID); err != nil {
			t.Fatal(err)
		}
		policy.CycleLimit, policy.DayLimit = 0, 1
		saved, err = events.SaveObservationRule(ctx, familyID, userID, policy)
		if err != nil || !saved {
			t.Fatalf("update observation threshold: %v", err)
		}
		beforeChange, err := events.ObservationReport(ctx, familyID, userID, day)
		if err != nil || len(beforeChange.Maintenance) != 1 || !beforeChange.Maintenance[0].Due {
			t.Fatalf("updating only the threshold reset the due date: %#v %v", beforeChange, err)
		}
		policy.EndState = "idle"
		saved, err = events.SaveObservationRule(ctx, familyID, userID, policy)
		if err != nil || !saved {
			t.Fatalf("change the observed end state: %v", err)
		}
		reset, err := events.ObservationReport(ctx, familyID, userID, day)
		if err != nil || len(reset.Maintenance) != 1 || reset.Maintenance[0].Due {
			t.Fatalf("changing the observed state did not reset the due date: %#v %v", reset, err)
		}
	})

	event := homeassistant.HAEvent{
		IntegrationID: integrationID, EntityID: "sensor.washer", Domain: "sensor",
		ApplianceRunID: "cycle-one", ObservedRuleID: rule.ID, ObservedStartAt: start,
		State: "completed", OccurredAt: start.Add(time.Minute),
	}
	if outcome, err := automation.ProcessEvent(ctx, familyID, event, event.OccurredAt); err == nil || outcome.Suggestion != nil {
		t.Fatalf("completion without a recorded start produced a suggestion: %#v %v", outcome, err)
	}
	event.State, event.OccurredAt = "running", start
	if outcome, err := automation.ProcessEvent(ctx, familyID, event, start); err != nil || outcome.Run == nil || outcome.Suggestion != nil {
		t.Fatalf("running result: %#v %v", outcome, err)
	}
	event.State, event.OccurredAt = "completed", start.Add(time.Minute)
	for i := 0; i < 2; i++ {
		outcome, err := NewAutomationRepository(db).ProcessEvent(ctx, familyID, event, event.OccurredAt)
		if err != nil || outcome.Suggestion == nil || outcome.Suggestion.Status != homeassistant.SuggestionPending || outcome.Duplicate != (i > 0) {
			t.Fatalf("completion result: %#v %v", outcome, err)
		}
	}
	var suggestions, quantity int
	if err := db.QueryRowContext(ctx, "SELECT count(*) FROM ha_linkage_suggestions").Scan(&suggestions); err != nil || suggestions != 1 {
		t.Fatalf("suggestions = %d, %v", suggestions, err)
	}
	if err := db.QueryRowContext(ctx, "SELECT quantity FROM product_batches").Scan(&quantity); err != nil || quantity != 3 {
		t.Fatalf("automatic inventory modification: quantity=%d %v", quantity, err)
	}

	quick, err := automation.SaveConsumableRecipe(ctx, homeassistant.ConsumableRecipe{
		FamilyID: familyID, CreatedByUserID: userID, Name: "Quick wash",
		Groups: []homeassistant.ConsumableRecipeGroup{{GroupID: group.ID, Quantity: 2, Unit: homeassistant.UnitCycle}},
	})
	if err != nil {
		t.Fatal(err)
	}
	rule.StartState, rule.CompleteState = "工作中", "洗涤完成"
	rule.ProgramEntityID = "select.missing"
	rule.ProgramRecipes = map[string]string{"快速洗": quick.ID}
	if _, err := automation.SaveLinkageRule(ctx, rule); err == nil {
		t.Fatal("missing program entity accepted")
	}
	rule.ProgramEntityID = "select.washer_mode"
	rule, err = automation.SaveLinkageRule(ctx, rule)
	if err != nil || rule.ProgramRecipes["快速洗"] != quick.ID {
		t.Fatalf("save program mapping: %#v %v", rule, err)
	}
	targets, err = events.ListEventTargets(ctx, nil)
	if err != nil || len(targets) != 1 || targets[0].ProgramEntityID != rule.ProgramEntityID ||
		targets[0].StartState != "工作中" || targets[0].CompleteState != "洗涤完成" {
		t.Fatalf("wrong program event target: %#v %v", targets, err)
	}
	for _, c := range []struct {
		id, program, wantProgram, wantRecipe string
	}{
		{"cycle-quick", "快速洗", "快速洗", quick.ID},
		{"cycle-unmapped", "羊毛洗", "", recipe.ID},
		{"cycle-no-program", "", "", recipe.ID},
	} {
		event.ApplianceRunID, event.Program, event.State = c.id, c.program, "running"
		event.ObservedStartAt = time.Now().UTC().Add(time.Second)
		event.OccurredAt = event.ObservedStartAt
		if _, err := automation.ProcessEvent(ctx, familyID, event, event.OccurredAt); err != nil {
			t.Fatal(err)
		}
		event.Program, event.State = "later-selected-program", "completed"
		event.OccurredAt = event.OccurredAt.Add(time.Hour)
		for i := 0; i < 2; i++ {
			outcome, err := automation.ProcessEvent(ctx, familyID, event, event.OccurredAt)
			if err != nil || outcome.Suggestion == nil || outcome.Suggestion.RecipeID != c.wantRecipe ||
				outcome.Suggestion.Program != c.wantProgram || outcome.Duplicate != (i > 0) {
				t.Fatalf("cycle %s: %#v %v", c.id, outcome, err)
			}
		}
	}
	list, err := automation.ListLinkageSuggestions(ctx, familyID, userID, homeassistant.SuggestionPending)
	if err != nil || len(list) != 4 {
		t.Fatalf("list pending suggestions: %#v %v", list, err)
	}
	if err := db.QueryRowContext(ctx, "SELECT quantity FROM product_batches").Scan(&quantity); err != nil || quantity != 3 {
		t.Fatalf("inventory changed before program confirmation: quantity=%d %v", quantity, err)
	}
	t.Run("suggestions require both washer and program access", func(t *testing.T) {
		store := NewPermissionRepository(db)
		set := func(entity string, allow bool) {
			t.Helper()
			if err := store.Upsert(ctx, homeassistant.EntityPermission{
				FamilyID: familyID, IntegrationID: integrationID, EntityID: entity,
				UserID: memberID, Role: homeassistant.RoleMember, CanView: allow,
			}); err != nil {
				t.Fatal(err)
			}
		}
		check := func(want int) {
			t.Helper()
			got, err := automation.ListLinkageSuggestions(ctx, familyID, memberID, homeassistant.SuggestionPending)
			if err != nil || len(got) != want {
				t.Fatalf("visible suggestions=%d want=%d err=%v", len(got), want, err)
			}
		}
		set("sensor.washer", true)
		set("select.washer_mode", false)
		check(0)
		set("select.washer_mode", true)
		check(len(list))
		for _, field := range []struct{ entity, section, flag string }{
			{"sensor.washer", "layout", "hidden"},
			{"select.washer_mode", "source", "management_only"},
		} {
			var original string
			if err := db.QueryRowContext(ctx, `SELECT current_attributes::text FROM ha_entities
WHERE family_id=$1 AND integration_id=$2 AND entity_id=$3`, familyID, integrationID, field.entity).Scan(&original); err != nil {
				t.Fatal(err)
			}
			if _, err := db.ExecContext(ctx, `UPDATE ha_entities SET current_attributes =
jsonb_set('{"layout":{},"source":{}}'::jsonb || current_attributes, ARRAY[$4::text,$5::text], 'true'::jsonb)
WHERE family_id=$1 AND integration_id=$2 AND entity_id=$3`, familyID, integrationID, field.entity, field.section, field.flag); err != nil {
				t.Fatal(err)
			}
			check(0)
			if got, err := automation.ListLinkageSuggestions(ctx, familyID, userID, homeassistant.SuggestionPending); err != nil || len(got) != 0 {
				t.Fatalf("non-daily source appeared in administrator suggestions: %v", err)
			}
			for _, decision := range []homeassistant.SuggestionDecision{homeassistant.DecisionIgnore, homeassistant.DecisionConfirm} {
				if _, err := automation.ResolveLinkageSuggestion(ctx, familyID, list[0].ID, decision, memberID, time.Now()); err == nil {
					t.Fatalf("non-daily source allowed %s", decision)
				}
			}
			if _, err := db.ExecContext(ctx, `UPDATE ha_entities SET current_attributes=$4::jsonb
WHERE family_id=$1 AND integration_id=$2 AND entity_id=$3`, familyID, integrationID, field.entity, original); err != nil {
				t.Fatal(err)
			}
			check(len(list))
		}
		set("sensor.washer", false)
		check(0)
		for _, decision := range []homeassistant.SuggestionDecision{homeassistant.DecisionIgnore, homeassistant.DecisionConfirm} {
			if _, err := automation.ResolveLinkageSuggestion(ctx, familyID, list[0].ID, decision, memberID, time.Now()); err == nil {
				t.Fatal("stale suggestion was actionable after access was removed")
			}
		}
	})
	for _, suggestion := range list {
		if suggestion.ApplianceRunID != "cycle-quick" {
			continue
		}
		for i := 0; i < 2; i++ {
			value, err := automation.ResolveLinkageSuggestion(ctx, familyID, suggestion.ID,
				homeassistant.DecisionConfirm, userID, time.Now().UTC())
			if err != nil || value.Status != homeassistant.SuggestionDeducted || value.Program != "快速洗" {
				t.Fatalf("confirm selected recipe: %#v %v", value, err)
			}
		}
	}
	if err := db.QueryRowContext(ctx, "SELECT quantity FROM product_batches").Scan(&quantity); err != nil || quantity != 1 {
		t.Fatalf("program recipe did not deduct two units exactly once: quantity=%d %v", quantity, err)
	}
	t.Run("device card grants commit together and stay with the selected account", func(t *testing.T) {
		var lightID, sensorID string
		if err := db.QueryRowContext(ctx, `
INSERT INTO ha_entities (family_id, integration_id, entity_id, domain, name,
    capabilities, current_attributes, is_visible, is_controllable)
VALUES ($1, $2, 'light.bed', 'light', 'Bedside light',
    '["on_off","brightness","set_color_temp"]'::jsonb,
    '{"source":{"registry_id":"lamp"}}'::jsonb, true, true)
RETURNING id::text`, familyID, integrationID).Scan(&lightID); err != nil {
			t.Fatal(err)
		}
		if err := db.QueryRowContext(ctx, `
INSERT INTO ha_entities (family_id, integration_id, entity_id, domain, name,
    current_attributes, is_visible, is_controllable)
VALUES ($1, $2, 'sensor.bed_power', 'sensor', 'Power',
    '{"source":{"registry_id":"meter"}}'::jsonb, true, false)
RETURNING id::text`, familyID, integrationID).Scan(&sensorID); err != nil {
			t.Fatal(err)
		}
		store := NewPermissionRepository(db)
		service := homeassistant.Service{Permissions: store}
		actor := homeassistant.Actor{FamilyID: familyID, UserID: userID, Role: homeassistant.RoleOwner}
		requests := []homeassistant.PermissionRequest{
			{IntegrationID: integrationID, UserID: memberID, Role: homeassistant.RoleMember,
				EntityRowID: lightID, EntityID: "light.bed", CanView: true, CanControl: true,
				AllowedCommands: []homeassistant.Command{homeassistant.CommandSetBrightness, homeassistant.CommandSetColorTemp}},
			{IntegrationID: integrationID, UserID: memberID, Role: homeassistant.RoleMember,
				EntityRowID: sensorID, EntityID: "sensor.bed_power", CanView: true, CanControl: true,
				AllowedCommands: []homeassistant.Command{homeassistant.CommandTurnOn}},
		}
		if err := service.UpdateDevicePermissions(ctx, actor, requests); err == nil {
			t.Fatal("accepted control of a read-only sensor")
		}
		if _, err := store.Get(ctx, familyID, integrationID, "light.bed", homeassistant.RoleMember, memberID); err == nil {
			t.Fatal("light permission persisted after the batch failed")
		}
		requests[1].CanControl, requests[1].AllowedCommands = false, nil
		if err := service.UpdateDevicePermissions(ctx, actor, requests); err != nil {
			t.Fatal(err)
		}
		for _, req := range requests {
			grant, err := store.Get(ctx, familyID, integrationID, req.EntityID, req.Role, req.UserID)
			if err != nil || !grant.CanView || grant.CanControl != req.CanControl ||
				len(grant.AllowedCommands) != len(req.AllowedCommands) {
				t.Fatalf("grant for %s = %+v, %v", req.EntityID, grant, err)
			}
			if _, err := store.Get(ctx, familyID, integrationID, req.EntityID, req.Role, peerID); err == nil {
				t.Fatalf("another account inherited grant for %s", req.EntityID)
			}
		}
	})
}
