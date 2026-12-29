package homeassistant

import (
	"context"
	"encoding/json"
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
	raw, _ := json.Marshal(v)
	for _, key := range []string{"refs", "proof", "light.", "private"} {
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
}
