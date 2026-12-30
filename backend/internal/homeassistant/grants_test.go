package homeassistant

import (
	"context"
	"encoding/json"
	"slices"
	"strings"
	"testing"
)

func TestGrantReviewIsScopedAndAdditive(t *testing.T) {
	actor := Actor{UserID: "owner", FamilyID: "family", Role: RoleOwner}
	integration := Integration{ID: "ha", FamilyID: actor.FamilyID, Enabled: true}
	target := GrantTarget{UserID: "member-1", Role: RoleMember, MembershipID: "membership-1"}
	req := GrantRequest{Operation: "preview", UserID: target.UserID, IntegrationID: integration.ID}
	light := HAEntity{ID: "light", FamilyID: actor.FamilyID, IntegrationID: integration.ID,
		DeviceID: "device", Domain: "light", EntityID: "light.kitchen", Name: "Light",
		Source: SourceMetadata{RegistryID: "registered", DeviceName: "Kitchen"},
		Capabilities: []string{"on_off", "brightness"}, IsVisible: true, IsControllable: true,
		CurrentState: "private-reading"}
	sensor := light
	sensor.ID, sensor.Domain, sensor.EntityID, sensor.IsControllable = "sensor", "sensor", "sensor.energy", false
	sensor.Source.RegistryID = "energy"
	hidden, maintenance, missing, routine, other := light, light, light, light, light
	hidden.ID, hidden.Layout.Hidden = "hidden", true
	maintenance.ID, maintenance.Source.ManagementOnly = "maintenance", true
	missing.ID, missing.Source.RegistryID = "missing", ""
	routine.ID, routine.Domain = "script", "script"
	other.ID, other.FamilyID = "other", "different"
	entities := []HAEntity{light, sensor, hidden, maintenance, missing, routine, other}
	preview, changes, err := PlanGrants(actor, req, target, integration, entities, nil)
	if err != nil || len(preview.Features) != 2 || len(changes) != 0 ||
		preview.Features[0].Card != preview.Features[1].Card || len(preview.Revision) != 64 {
		t.Fatalf("preview = %#v %v", preview, err)
	}
	data, err := json.Marshal(preview)
	if err != nil || strings.Contains(string(data), "private-reading") || strings.Contains(string(data), "registered") {
		t.Fatalf("unexpected preview data %s", data)
	}
	req.Operation, req.Revision, req.Access = "apply", preview.Revision, "control"
	req.IDs = []string{"light", "sensor"}
	result, updates, err := PlanGrants(actor, req, target, integration, entities, nil)
	if err != nil || result.Applied != 2 || len(updates) != 2 || updates[0].UserID != target.UserID ||
		updates[1].UserID != target.UserID || !updates[0].CanControl ||
		!slices.Contains(updates[0].AllowedCommands, CommandSetBrightness) ||
		!updates[1].CanView || updates[1].CanControl || len(updates[1].AllowedCommands) != 0 {
		t.Fatalf("invalid grants %#v, %v", updates, err)
	}
	reject := func(a Actor, r GrantRequest, entries []HAEntity, grants []EntityPermission) {
		t.Helper()
		if _, updates, err := PlanGrants(a, r, target, integration, entries, grants); err == nil || len(updates) != 0 {
			t.Fatalf("stale or invalid review accepted %+v", r)
		}
	}
	reject(actor, req, entities, updates)
	changed := target
	changed.MembershipID = "rejoined"
	if _, _, err := PlanGrants(actor, req, changed, integration, entities, nil); err == nil {
		t.Fatal("reused revision for new membership")
	}
	otherAccount := req
	otherAccount.UserID = "member-2"
	reject(actor, otherAccount, entities, nil)
	peer := updates[0]
	peer.UserID = otherAccount.UserID
	if _, _, err := PlanGrants(actor, req, target, integration, entities, []EntityPermission{peer}); err != nil {
		t.Fatalf("another member affected the review: %v", err)
	}
	reject(Actor{UserID: "second", FamilyID: actor.FamilyID, Role: RoleAdmin}, req, entities, nil)
	replaced := slices.Clone(entities)
	replaced[0].Source.RegistryID = "replacement"
	reject(actor, req, replaced, nil)
	replaced[0] = light
	replaced[0].Layout.Group = "merged"
	reject(actor, req, replaced, nil)
	for _, invalid := range []string{"light", "hidden", "maintenance", "missing", "script", "other"} {
		req.IDs = []string{"light", invalid}
		reject(actor, req, entities, nil)
	}
	req.Access, req.IDs = "view", []string{"light"}
	if _, grants, err := PlanGrants(actor, req, target, integration, entities, nil); err != nil ||
		len(grants) != 1 || !grants[0].CanView || grants[0].CanControl || len(grants[0].AllowedCommands) != 0 {
		t.Fatalf("view-only grants %#v %v", grants, err)
	}
	actor.Role = RoleMember
	if _, err := (&Service{}).ReviewGrants(context.Background(), actor, req); businessCode(t, err) != CodeForbidden {
		t.Fatalf("member grant review = %v", err)
	}
}

func TestAccountGrantDoesNotAuthorizeAnotherMember(t *testing.T) {
	ctx := context.Background()
	actor := Actor{FamilyID: "family", UserID: "bob", Role: RoleMember}
	integration := contractIntegration(actor.FamilyID, "ha")
	entity := contractEntity(actor.FamilyID, integration.ID, "light.room")
	peer := contractPermission(actor.FamilyID, integration.ID, entity.EntityID, actor.Role, CommandTurnOn)
	peer.UserID = "alice"
	// Even a repository returning a different account's permission must fail closed.
	service, _, _, repo, _, _, client := contractService(integration, entity, peer)
	if items, err := service.ListEntities(ctx, actor, integration.ID, false); err != nil || len(items) != 0 {
		t.Fatalf("another member's entity leaked: %+v %v", items, err)
	}
	if _, err := service.GetState(ctx, actor, integration.ID, entity.EntityID); businessCode(t, err) != CodeForbidden {
		t.Fatalf("another member's state leaked: %v", err)
	}
	req := CommandRequest{Command: CommandTurnOn, RequestID: contractRequestID}
	if _, err := service.ExecuteCommand(ctx, actor, integration.ID, entity.EntityID, req); businessCode(t, err) != CodeForbidden {
		t.Fatalf("another member's command accepted: %v", err)
	}
	if client.stateCalls != 0 || client.executeCalls != 0 {
		t.Fatal("unexpected HA request")
	}
	shared, denied := peer, peer
	shared.UserID = ""
	denied.UserID, denied.CanView, denied.CanControl, denied.AllowedCommands = actor.UserID, false, false, nil
	repo.items["shared"], repo.items["deny"] = shared, denied
	if items, err := service.ListPermissions(ctx, actor); err != nil || len(items) != 0 {
		t.Fatalf("denied account inherited shared grant: %+v %v", items, err)
	}
	actor.UserID = peer.UserID
	if items, err := service.ListPermissions(ctx, actor); err != nil || len(items) != 1 || items[0].UserID != peer.UserID {
		t.Fatalf("personal grant was not isolated: %+v %v", items, err)
	}
}

func TestAssistantGrantKeepsSpecialCommandsManual(t *testing.T) {
	for _, domain := range []string{"climate", "media_player", "scene", "script"} {
		e := HAEntity{Domain: domain, IsControllable: true, FanModes: []string{"low"},
			Capabilities: []string{"volume_up", "volume_down", "volume_mute", "set_fan_mode"}}
		if commands := grantCommands(e); len(commands) != 0 {
			t.Fatalf("%s unexpected commands %v", domain, commands)
		}
	}
}

func TestAssistantGrantCompletesRoutineControlsWithoutRemovingManualControls(t *testing.T) {
	actor := Actor{UserID: "owner", FamilyID: "family", Role: RoleOwner}
	integration := Integration{ID: "ha", FamilyID: actor.FamilyID, Enabled: true}
	target := GrantTarget{UserID: "member", Role: RoleMember, MembershipID: "membership"}
	entity := HAEntity{ID: "row", FamilyID: actor.FamilyID, IntegrationID: integration.ID,
		EntityID: "light.bed", Domain: "light", IsVisible: true, IsControllable: true,
		Source: SourceMetadata{RegistryID: "bed"},
		Capabilities: []string{"on_off", "brightness", "set_color_temp", "set_light_effect"}}
	partial := EntityPermission{EntityRowID: entity.ID, EntityID: entity.EntityID,
		FamilyID: actor.FamilyID, IntegrationID: integration.ID, UserID: target.UserID,
		Role: target.Role, CanView: true, CanControl: true,
		AllowedCommands: []Command{CommandTurnOn, CommandSetColorTemp}}
	req := GrantRequest{Operation: "preview", IntegrationID: integration.ID, UserID: target.UserID}
	entities, permissions := []HAEntity{entity}, []EntityPermission{partial}
	preview, _, err := PlanGrants(actor, req, target, integration, entities, permissions)
	if err != nil || len(preview.Features) != 1 || preview.Features[0].Control {
		t.Fatalf("partial permission treated as complete: %+v, %v", preview, err)
	}
	req.Operation, req.Revision, req.Access, req.IDs = "apply", preview.Revision, "control", []string{entity.ID}
	_, updates, err := PlanGrants(actor, req, target, integration, entities, permissions)
	if err != nil || len(updates) != 1 {
		t.Fatalf("could not complete the grant: %+v, %v", updates, err)
	}
	commands := updates[0].AllowedCommands
	if len(commands) != 5 || !slices.Contains(commands, CommandSetColorTemp) ||
		!slices.Contains(commands, CommandSetBrightness) || slices.Contains(commands, CommandSetLightEffect) {
		t.Fatalf("incorrect command list: %v", commands)
	}
	req.Operation = "preview"
	complete, _, err := PlanGrants(actor, req, target, integration, entities, updates)
	if err != nil || len(complete.Features) != 1 || !complete.Features[0].Control {
		t.Fatalf("completed permission still needs a grant: %+v, %v", complete, err)
	}
}
