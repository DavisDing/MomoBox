package homeassistant

import (
	"context"
	"encoding/json"
	"slices"
	"strings"
	"testing"
)

type testFusionClient struct {
	*contractHAClient
	snap          *FusionSnapshot
	planRequested bool
	edits         []FusionEdit
	onRead        func()
}

func (c *testFusionClient) ReadFusion(_ context.Context, _, _ string, plan bool) (*FusionSnapshot, error) {
	c.planRequested = plan
	if c.onRead != nil {
		c.onRead()
	}
	return c.snap, nil
}
func (c *testFusionClient) EditFusion(_ context.Context, _, _ string, edit FusionEdit) error {
	c.edits = append(c.edits, edit)
	return nil
}

type testFloorPermissions struct {
	*contractPermissionRepo
	readers []string
}

func (p *testFloorPermissions) FloorUsers(context.Context, Actor, string) ([]string, error) {
	return p.readers, nil
}
func (p *testFloorPermissions) SetFloorAccess(context.Context, Actor, string, FloorGrant) error {
	return nil
}

func TestFusionVisibilityAndRevision(t *testing.T) {
	ctx := context.Background()
	integration := contractIntegration("family", "ha")
	row := contractEntity("family", "ha", "light.kitchen")
	row.Name = "Kitchen light"
	row.ID = "30000000-0000-4000-8000-000000000001"
	member := Actor{FamilyID: "family", UserID: "member", Role: RoleMember}
	owner := Actor{FamilyID: "family", UserID: "owner", Role: RoleOwner}
	admin := Actor{FamilyID: "family", UserID: "admin", Role: RoleAdmin}
	svc, _, _, perms, _, _, client := contractService(integration, row,
		contractPermission("family", "ha", row.EntityID, RoleMember),
		contractPermission("family", "ha", row.EntityID, RoleOwner, CommandTurnOn, CommandTurnOff, CommandSetBrightness))
	group := strings.Repeat("a", 32)
	src := FusionSource{Group: group, Name: "Kitchen", Proof: sourceProof(row.EntityID, row.Source), Published: true}
	snap := &FusionSnapshot{Revision: "fusion-" + strings.Repeat("b", 64), Paired: true, Entities: map[string]FusionSource{row.EntityID: src},
		Plan: &FloorPlan{Model: FloorModel{Outline: [][]float64{{0, 0}, {1, 0}, {1, 1}}, View: []float64{0, 1}},
			Pins: []FloorPin{{Group: group, Point: []float64{1, 1}, Refs: []string{row.EntityID}}, {Group: group, Point: []float64{3, 4}, Refs: []string{"light.private"}}}}}
	adapter := &testFusionClient{contractHAClient: client, snap: snap}
	grants := &testFloorPermissions{contractPermissionRepo: perms}
	svc.Client = adapter
	svc.Permissions = grants
	read := func(actor Actor) FusionView {
		t.Helper()
		view, err := svc.Fusion(ctx, actor, "ha")
		if err != nil {
			t.Fatal(err)
		}
		return view
	}
	if v := read(member); adapter.planRequested || v.Plan != nil || v.Paired || v.Layout[row.ID].Published || v.Layout[row.ID].Group != group {
		t.Fatalf("ungranted: %+v", v)
	}
	grants.readers = []string{"member", "admin"}
	if v := read(admin); v.Plan == nil || len(v.Plan.Pins) != 0 || !v.Layout[row.ID].Published {
		t.Fatalf("catalog must not grant pins: %+v", v)
	}
	v := read(member)
	if !adapter.planRequested || v.Plan == nil || len(v.Plan.Pins) != 1 || len(v.Readers) != 0 {
		t.Fatalf("visible: %+v", v)
	}
	snap.Entities["light.private"] = FusionSource{Group: group, Name: "Private", Proof: "private"}
	snap.Plan.Pins[0].Refs = []string{row.EntityID, "light.private"}
	snap.Plan.Pins[0].LampRef = "light.private"
	snap.Plan.Pins[0].LampID = row.ID
	partial := read(member)
	if partial.Layout[row.ID].Name == src.Name || partial.Plan.Pins[0].LampID != "" || partial.Plan.Pins[0].LampRef != "" {
		t.Fatalf("partial group disclosed alias or lamp: %+v", partial)
	}
	snap.Revision = "fusion-" + strings.Repeat("c", 64)
	if read(member).Revision != partial.Revision {
		t.Fatal("private changes invalidated member revision")
	}
	snap.Plan.Pins[0].LampRef = row.EntityID
	v = read(member)
	if v.Plan.Pins[0].LampID != row.ID {
		t.Fatal("visible lamp did not light the pin")
	}
	raw, _ := json.Marshal(v)
	for _, key := range []string{"refs", "proof", "lamp_ref", "light.", "private"} {
		if strings.Contains(string(raw), key) {
			t.Fatalf("exposed upstream data: %s", key)
		}
	}
	snap.Plan.Pins[0].Point[0] = 7
	if read(member).Plan.Revision == v.Plan.Revision {
		t.Fatal("HA point move did not invalidate the view")
	}
	adapter.onRead = func() { grants.readers = nil }
	if read(member).Plan != nil {
		t.Fatal("revoked during HA read")
	}
	adapter.onRead = nil
	src.Proof = "foreign"
	snap.Entities[row.EntityID] = src
	if v := read(owner); len(v.Layout) != 0 || len(v.Plan.Pins) != 0 {
		t.Fatal("changed identity inherited a pin")
	}
	snap.Plan.Model.Items = [][]any{{"b", 1., 2., 3., 4., 5., 6., "https://invalid"}}
	if v := read(owner); v.Plan != nil {
		t.Fatal("invalid geometry forwarded")
	}
	req := LayoutRequest{Action: "publish", Name: "Kitchen", Members: []LayoutMember{{ID: row.ID, Revision: snap.Revision}}}
	if svc.ChangeLayout(ctx, owner, "ha", req) == nil {
		t.Fatal("missing approval accepted")
	}
	req.Approved, req.Exclusive = true, true
	if svc.ChangeLayout(ctx, member, "ha", req) == nil || len(adapter.edits) != 0 {
		t.Fatal("member published")
	}
	if err := svc.ChangeLayout(ctx, owner, "ha", req); err != nil {
		t.Fatal(err)
	}
	if len(adapter.edits) != 1 || adapter.edits[0].Revision != snap.Revision || adapter.edits[0].Entities[row.EntityID] != sourceProof(row.EntityID, row.Source) {
		t.Fatal("lost source proof")
	}
	approval := adapter.edits[0].Approval
	if approval == nil || !approval.Approved || !approval.Exclusive ||
		!slices.Equal(approval.Commands[row.EntityID], []Command{CommandTurnOn, CommandTurnOff, CommandSetBrightness}) {
		t.Fatal("missing command ceiling on single publication")
	}
	wire, err := json.Marshal(adapter.edits[0])
	if err != nil || !strings.Contains(string(wire), `"approval":{"approved":true,"exclusive":true,"commands":{"light.kitchen":["turn_on","turn_off","set_brightness"]}}`) {
		t.Fatalf("unexpected NAS to Fusion approval: %s %v", wire, err)
	}
	req.Members[0].Revision = ""
	if svc.ChangeLayout(ctx, owner, "ha", req) == nil || len(adapter.edits) != 1 {
		t.Fatal("allowed stale local override")
	}
	req.Action, req.Name, req.Members[0].Revision = "publish_batch", "", snap.Revision
	if svc.ChangeLayout(ctx, admin, "ha", req) == nil || len(adapter.edits) != 1 {
		t.Fatal("batch action bypassed entity control permission")
	}
	if err := svc.ChangeLayout(ctx, owner, "ha", req); err != nil {
		t.Fatal(err)
	}
	if len(adapter.edits) != 2 || adapter.edits[1].Action != "publish_batch" ||
		adapter.edits[1].Name != "" || adapter.edits[1].Entities[row.EntityID] != sourceProof(row.EntityID, row.Source) {
		t.Fatal("batch action lost server-owned source identity")
	}
	if adapter.edits[1].Approval == nil || !slices.Equal(adapter.edits[1].Approval.Commands[row.EntityID], approval.Commands[row.EntityID]) {
		t.Fatal("batch publication changed the reviewed command ceiling")
	}
}

func TestFusionClimateOptionalCommandScope(t *testing.T) {
	ac := HAEntity{Domain: "climate", IsControllable: true, HVACModes: []string{"off", "cool"}, FanModes: []string{"quiet"},
		Capabilities: []string{"hvac_mode", "temperature", "set_swing_mode"}}
	core := []Command{CommandSetHVACMode, CommandSetTemperature}
	granted := []Command{CommandSetHVACMode, CommandSetTemperature, CommandSetFanMode}
	if got := bridgeCommands(ac, granted); !slices.Equal(got, core) {
		t.Fatalf("unsupported fan or ungranted swing included: %v", got)
	}
	ac.Capabilities = append(ac.Capabilities, "set_fan_mode")
	if got := bridgeCommands(ac, granted); !slices.Equal(got, granted) {
		t.Fatalf("supported fan grant lost: %v", got)
	}
	ac.HVACModes = nil
	if bridgeCommands(ac, granted) != nil {
		t.Fatal("missing HVAC control accepted")
	}
}

func TestFusionGrantReviewUsesSharedLayout(t *testing.T) {
	actor := Actor{UserID: "owner", FamilyID: "family", Role: RoleOwner}
	integration := contractIntegration(actor.FamilyID, "ha")
	target := GrantTarget{UserID: "member", Role: RoleMember, MembershipID: "membership"}
	light := contractEntity(actor.FamilyID, integration.ID, "light.desk")
	light.Layout = DeviceLayout{Group: "obsolete", Hidden: true}
	hidden := contractEntity(actor.FamilyID, integration.ID, "light.hidden")
	replaced := contractEntity(actor.FamilyID, integration.ID, "light.replaced")
	group := strings.Repeat("a", 32)
	snap := &FusionSnapshot{Revision: "fusion-" + strings.Repeat("e", 64), Entities: map[string]FusionSource{
		light.EntityID:    {Group: group, Name: "Desk", Area: "Study", Proof: sourceProof(light.EntityID, light.Source)},
		hidden.EntityID:   {Group: group, Hidden: true, Proof: sourceProof(hidden.EntityID, hidden.Source)},
		replaced.EntityID: {Group: group, Proof: "different"},
	}}
	req := GrantRequest{Operation: "preview", UserID: target.UserID, IntegrationID: integration.ID, connection: &integration, fusion: snap}
	entities := []HAEntity{light, hidden, replaced}
	preview, _, err := PlanGrants(actor, req, target, integration, entities, nil)
	if err != nil || len(preview.Features) != 1 || preview.Features[0].Card != "group/"+group ||
		preview.Features[0].Device != "Desk" || preview.Features[0].Area != "Study" {
		t.Fatalf("unexpected Fusion grant preview: %+v %v", preview, err)
	}
	req.Operation, req.Access, req.IDs, req.Revision = "apply", "view", []string{light.ID}, preview.Revision
	if _, changes, err := PlanGrants(actor, req, target, integration, entities, nil); err != nil || len(changes) != 1 {
		t.Fatalf("unchanged Fusion preview rejected: %v", err)
	}
	snap.Revision = "fusion-" + strings.Repeat("f", 64)
	if _, changes, err := PlanGrants(actor, req, target, integration, entities, nil); err == nil || len(changes) != 0 {
		t.Fatal("stale Fusion revision reused")
	}
}
