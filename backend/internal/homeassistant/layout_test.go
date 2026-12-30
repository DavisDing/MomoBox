package homeassistant

import (
	"context"
	"testing"
)

type layoutRepo struct {
	contractEntityRepo
	saved map[string]DeviceLayout
}

func (r *layoutRepo) SaveLayouts(_ context.Context, _, _ string, updated map[string]DeviceLayout, revisions map[string]string) error {
	r.saved = updated
	return nil
}

func TestLayoutScopeRevisionAndGrouping(t *testing.T) {
	ctx := context.Background()
	repo := &layoutRepo{}
	repo.items = map[string]HAEntity{
		"a": {ID: "a", FamilyID: "family", IntegrationID: "ha"},
		"b": {ID: "b", FamilyID: "family", IntegrationID: "ha", Layout: DeviceLayout{Revision: "v", Hidden: true}},
		"c": {ID: "c", FamilyID: "other", IntegrationID: "ha"},
		"d": {ID: "d", FamilyID: "family", IntegrationID: "ha", Source: SourceMetadata{ManagementOnly: true}},
	}
	service := Service{Entities: repo}
	actor := Actor{FamilyID: "family", UserID: "one", Role: RoleMember}
	op := LayoutRequest{Action: "group", Name: "客厅", Members: []LayoutMember{{ID: "a"}, {ID: "b", Revision: "v"}}}
	if err := service.ChangeLayout(ctx, actor, "ha", op); err == nil {
		t.Fatal("member changed shared layout")
	}
	actor.Role = RoleAdmin
	for _, invalid := range []LayoutMember{{ID: "a"}, {ID: "b"}, {ID: "c"}, {ID: "d"}} {
		bad := op
		bad.Members = []LayoutMember{{ID: "a"}, invalid}
		if err := service.ChangeLayout(ctx, actor, "ha", bad); err == nil || repo.saved != nil {
			t.Fatalf("invalid selection committed: %+v", invalid)
		}
	}
	if err := service.ChangeLayout(ctx, actor, "ha", op); err != nil {
		t.Fatal(err)
	}
	a, b := repo.saved["a"], repo.saved["b"]
	if a.Group == "" || a.Group != b.Group || a.Name != "客厅" || !b.Hidden || b.Revision == "v" {
		t.Fatalf("bad group: %+v", repo.saved)
	}
	for _, action := range []string{"split", "hide", "show", "reset"} {
		op.Action, op.Name = action, ""
		if err := service.ChangeLayout(ctx, actor, "ha", op); err != nil {
			t.Fatal(err)
		}
		a, b = repo.saved["a"], repo.saved["b"]
		if action == "split" && a.Group == b.Group || action == "hide" && !a.Hidden ||
			(action == "show" || action == "reset") && b.Hidden || action == "reset" && b.Group != "" {
			t.Fatalf("bad %s: %+v", action, repo.saved)
		}
	}
}

func TestDiscoveryPlanIgnoresReadingsAndOrderButDetectsReplacement(t *testing.T) {
	a := HAEntity{EntityID: "sensor.a", Source: SourceMetadata{RegistryID: "a"}}
	b := HAEntity{EntityID: "sensor.b", Source: SourceMetadata{RegistryID: "b"}}
	previous := []HAEntity{a, b}
	original := DiscoveryPlan(Integration{ID: "ha"}, nil, nil, previous, previous)
	a.ID, a.CurrentState = "temporary", "26"
	plan := DiscoveryPlan(Integration{ID: "ha"}, nil, nil, previous, []HAEntity{b, a})
	if len(plan.Changes) != 0 || plan.Revision != original.Revision {
		t.Fatal("transient state invalidated preview")
	}
	a.Source.RegistryID = "replacement"
	plan = DiscoveryPlan(Integration{ID: "ha"}, nil, nil, previous, []HAEntity{b, a})
	if len(plan.Changes) != 1 || plan.Changes[0].Action != "update" || plan.Revision == original.Revision {
		t.Fatal("replacement missed")
	}
}

func TestStandaloneLayoutAliasRespectsMemberVisibility(t *testing.T) {
	integration := contractIntegration("family", "ha")
	row := contractEntity("family", "ha", "light.public")
	row.Name = "Desk"
	row.Layout = DeviceLayout{Group: "combined", Name: "Desk and private bedroom"}
	allow := contractPermission("family", "ha", row.EntityID, RoleMember)
	svc, _, repo, _, _, _, _ := contractService(integration, row, allow)
	member := Actor{FamilyID: "family", UserID: "reader", Role: RoleMember}
	read := func(want string) {
		t.Helper()
		rows, err := svc.ListEntities(context.Background(), member, "ha", false)
		if err != nil || len(rows) != 1 || rows[0].Layout.Name != want {
			t.Fatalf("unexpected member alias: %+v %v", rows, err)
		}
	}
	read(row.Layout.Name)
	private := contractEntity("family", "ha", "light.private")
	private.Layout = row.Layout
	repo.items[entityKey("ha", private.EntityID)] = private
	read(row.Name)
}

func TestStaleCardCannotCommandReplacementAndCatalogProofIsRestricted(t *testing.T) {
	integration := contractIntegration("family-a", "ha")
	entity := contractEntity(integration.FamilyID, integration.ID, "light.kitchen")
	entity.Source.RegistryID = "registered"
	allow := contractPermission(integration.FamilyID, integration.ID, entity.EntityID, RoleMember, CommandTurnOn)
	service, _, _, _, _, _, client := contractService(integration, entity, allow)
	ctx := context.Background()
	member := Actor{FamilyID: integration.FamilyID, UserID: "member", Role: RoleMember}
	command := CommandRequest{ExpectedEntityID: "previous", Command: CommandTurnOn, RequestID: contractRequestID}
	if _, err := service.ExecuteCommand(ctx, member, integration.ID, entity.EntityID, command); businessCode(t, err) != CodeForbidden || client.executeCalls != 0 {
		t.Fatal("stale card allowed")
	}
	visible, err := service.ListEntities(ctx, member, integration.ID, false)
	if err != nil || len(visible) != 1 || visible[0].BindingProof != "" {
		t.Fatal("unexpected member metadata")
	}
	admin := Actor{FamilyID: integration.FamilyID, UserID: "admin", Role: RoleAdmin}
	rows, err := service.ListEntityCatalog(ctx, admin, integration.ID)
	if err != nil || len(rows) != 1 || len(rows[0].BindingProof) != 64 {
		t.Fatal("missing draft binding check")
	}
}
func TestDiscoveryPlanBindsDevicesEntityMetadataAndConnection(t *testing.T) {
	connection := contractIntegration("family", "ha")
	a := HADevice{ID: "row", HADeviceID: "a", Name: "Plug", Enabled: true}
	b := HADevice{ID: "row2", HADeviceID: "b", Name: "Lamp", Enabled: true}
	entity := contractEntity("family", "ha", "light.desk")
	before := []HAEntity{entity}
	previous := []HADevice{a, b}
	plan := func(c Integration, devices []HADevice, next HAEntity) DiscoveryDTO {
		return DiscoveryPlan(c, previous, devices, before, []HAEntity{next})
	}
	base := plan(connection, previous, entity)
	a.ID = "generated"
	if reordered := plan(connection, []HADevice{b, a}, entity); base.Revision == "" ||
		base.Revision != reordered.Revision || len(reordered.Changes) != 0 {
		t.Fatal("new transient device IDs or ordering changed the preview")
	}
	a.AreaName = "Study"
	for _, devices := range [][]HADevice{{a, b}, {b}, {previous[0], b, {HADeviceID: "c", Name: "Extra"}}} {
		next := plan(connection, devices, entity)
		if next.Revision == base.Revision || len(next.Changes) != 1 || next.Changes[0].EntityID != "" {
			t.Fatalf("device-only difference missed: %+v", next)
		}
	}
	changed := entity
	changed.Domain = "switch"
	if plan(connection, previous, changed).Revision == base.Revision {
		t.Fatal("domain difference missed")
	}
	changed = entity
	changed.Layout.Revision = "new"
	if DiscoveryPlan(connection, previous, previous, []HAEntity{changed}, before).Revision == base.Revision {
		t.Fatal("concurrent layout update missed")
	}
	connection.AccessTokenCiphertext = []byte("rotated")
	if plan(connection, previous, entity).Revision == base.Revision {
		t.Fatal("connection change missed")
	}
}
