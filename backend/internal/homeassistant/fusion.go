package homeassistant

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

type FusionClient interface {
	ReadFusion(context.Context, string, string, bool) (*FusionSnapshot, error)
	EditFusion(context.Context, string, string, FusionEdit) error
}

type FloorAccessStore interface {
	FloorUsers(context.Context, Actor, string) ([]string, error)
	SetFloorAccess(context.Context, Actor, string, FloorGrant) error
}

type FloorGrant struct {
	UserID string `json:"user_id"`
	View   *bool  `json:"view"`
}

type FusionEdit struct {
	Action   string            `json:"action"`
	Revision string            `json:"revision"`
	Name     string            `json:"name"`
	Entities map[string]string `json:"entities"`
	Approval *FusionApproval   `json:"approval,omitempty"`
	Idle     *float64          `json:"idle_w,omitempty"`
	Active   *float64          `json:"active_w,omitempty"`
}

// Keep the approval and its limits together. A bridge that ignores the
// command ceiling must not receive a usable standalone approval.
type FusionApproval struct {
	Approved  bool                 `json:"approved"`
	Exclusive bool                 `json:"exclusive"`
	Commands  map[string][]Command `json:"commands,omitempty"`
}

type FusionSnapshot struct {
	Revision string                  `json:"revision"`
	Entities map[string]FusionSource `json:"entities"`
	Plan     *FloorPlan              `json:"plan"`
	Paired   bool                    `json:"paired"`
	Blocked  bool                    `json:"blocked"`
}

type FusionSource struct {
	Group     string `json:"group"`
	Name      string `json:"name"`
	Area      string `json:"area"`
	Proof     string `json:"proof,omitempty"`
	Hidden    bool   `json:"hidden"`
	Published bool   `json:"published,omitempty"`
}

type FloorPin struct {
	Refs    []string  `json:"refs,omitempty"`
	Group   string    `json:"group"`
	Point   []float64 `json:"point"`
	LampRef string    `json:"lamp_ref,omitempty"`
	LampID  string    `json:"lamp_id,omitempty"`
}

type FloorPlan struct {
	Revision string     `json:"revision"`
	Model    FloorModel `json:"model"`
	Pins     []FloorPin `json:"pins"`
}

type FloorModel struct {
	Outline  [][]float64 `json:"outline"`
	Slabs    [][]float64 `json:"slabs"`
	Walls    [][]float64 `json:"walls"`
	Windows  [][]float64 `json:"windows"`
	Glass    [][]float64 `json:"glass"`
	Panes    [][]float64 `json:"panes"`
	Doors    [][]float64 `json:"doors"`
	Items    [][]any     `json:"items"`
	Polygons [][]any     `json:"polygons"`
	View     []float64   `json:"view"`
	Lighting []float64   `json:"lighting,omitempty"`
}

type FusionView struct {
	Revision string                  `json:"revision"`
	Layout   map[string]FusionSource `json:"layout"`
	Plan     *FloorPlan              `json:"plan,omitempty"`
	Readers  []string                `json:"readers,omitempty"`
	Paired   bool                    `json:"paired,omitempty"`
	Blocked  bool                    `json:"blocked,omitempty"`
}

func sourceProof(id string, src SourceMetadata) string {
	if src.RegistryID == "" {
		return ""
	}
	digest := sha256.Sum256([]byte(strings.Join([]string{id, src.RegistryID, src.DeviceRegistryID, src.Platform, src.ConfigEntry}, "\x00")))
	return hex.EncodeToString(digest[:])
}

var fusionRevision = regexp.MustCompile("^fusion-[0-9a-f]{64}$")
var groupID = regexp.MustCompile("^[0-9a-f]{32}([0-9a-f]{32})?$")

func (s *Service) SetFloorAccess(ctx context.Context, a Actor, id string, g FloorGrant) error {
	if err := validateActor(a); err != nil {
		return err
	}
	if !a.Role.CanManagePermissions() {
		return businessError(CodeForbidden, "only managers can share a floor plan", nil)
	}
	if !validateUUIDLike(id) || !validateUUIDLike(g.UserID) || g.View == nil {
		return businessError(CodeInvalidArgument, "invalid floor grant", nil)
	}
	store, ok := s.Permissions.(FloorAccessStore)
	if !ok {
		return businessError(CodeNotConfigured, "floor access unavailable", nil)
	}
	if a.Role != RoleOwner {
		readers, err := store.FloorUsers(ctx, a, id)
		if err != nil {
			return err
		}
		if !slices.Contains(readers, a.UserID) || g.UserID == a.UserID {
			return businessError(CodeForbidden, "only an authorized manager can share a floor plan", nil)
		}
	}
	return store.SetFloorAccess(ctx, a, id, g)
}

func (s *Service) Fusion(ctx context.Context, a Actor, id string) (FusionView, error) {
	var result FusionView
	if err := validateActor(a); err != nil {
		return result, err
	}
	adapter, ok := s.Client.(FusionClient)
	if !ok {
		return result, businessError(CodeNotConfigured, "Fusion unavailable", nil)
	}
	integration, token, err := s.integrationWithToken(ctx, a.FamilyID, id)
	if err != nil {
		return result, err
	}
	manager := a.Role.CanManageIntegration()
	allowFloor := a.Role == RoleOwner
	store, hasFloorStore := s.Permissions.(FloorAccessStore)
	if !allowFloor && hasFloorStore {
		readers, err := store.FloorUsers(ctx, a, id)
		if err != nil {
			return result, err
		}
		allowFloor = slices.Contains(readers, a.UserID)
	}
	snap, err := adapter.ReadFusion(ctx, integration.BaseURL, token, allowFloor)
	if err != nil {
		return result, businessError(CodeIntegrationUnavailable, "Fusion unavailable", nil)
	}
	if snap == nil {
		return result, businessError(CodeNotFound, "Fusion not installed", nil)
	}
	if !fusionRevision.MatchString(snap.Revision) {
		return result, businessError(CodeIntegrationUnavailable, "invalid Fusion snapshot", nil)
	}
	visible, err := s.ListEntities(ctx, a, id, false)
	if err != nil {
		return result, err
	}
	rows := visible
	if manager {
		rows, err = s.ListEntityCatalog(ctx, a, id)
		if err != nil {
			return result, err
		}
		result.Paired = snap.Paired
		result.Blocked = snap.Blocked
	}
	if hasFloorStore {
		readers, err := store.FloorUsers(ctx, a, id)
		if err != nil {
			return result, err
		}
		// Grants can change while waiting for HA.
		allowFloor = allowFloor && (a.Role == RoleOwner || slices.Contains(readers, a.UserID))
		if manager && allowFloor {
			result.Readers = readers
		}
	}
	current, err := s.Integrations.Get(ctx, a.FamilyID, id)
	if err != nil || !sameActiveConnection(current, integration) {
		return FusionView{}, businessError(CodeNotConfigured, "HA connection changed", nil)
	}
	result.Revision = snap.Revision
	result.Layout = make(map[string]FusionSource)
	unseen := make(map[string]int)
	for _, item := range snap.Entities {
		unseen[item.Group]++
	}
	for _, row := range rows {
		item, found := snap.Entities[row.EntityID]
		if !found || row.Source.ManagementOnly || item.Proof == "" || item.Proof != sourceProof(row.EntityID, row.Source) || !groupID.MatchString(item.Group) {
			continue
		}
		item.Proof = ""
		if !manager {
			item.Published = false
			if !item.Hidden {
				unseen[item.Group]--
			}
		}
		result.Layout[row.ID] = item
	}
	if !manager {
		// A shared alias can describe other members of a partially visible group.
		names := make(map[string]string)
		for _, row := range rows {
			if item, ok := result.Layout[row.ID]; ok && unseen[item.Group] > 0 {
				name := strings.TrimSpace(row.Name)
				if name == "" {
					name = row.EntityID
				}
				if !item.Hidden && (names[item.Group] == "" || name < names[item.Group]) {
					names[item.Group] = name
				}
				item.Name = name
				result.Layout[row.ID] = item
			}
		}
		for id, item := range result.Layout {
			if name := names[item.Group]; name != "" && !item.Hidden {
				item.Name = name
				result.Layout[id] = item
			}
		}
		content, err := json.Marshal(result.Layout)
		if err != nil {
			return FusionView{}, err
		}
		digest := sha256.Sum256(content)
		result.Revision = "fusion-" + hex.EncodeToString(digest[:])
	}
	if allowFloor && snap.Plan != nil && validFloorModel(snap.Plan.Model) {
		sources := map[string]string{}
		lamps := map[string]string{}
		for _, row := range visible {
			if item, ok := result.Layout[row.ID]; ok && !item.Hidden {
				sources[row.EntityID] = item.Group
				if row.Domain == "light" && strings.HasPrefix(row.EntityID, "light.") {
					lamps[row.EntityID] = row.ID
				}
			}
		}
		plan := *snap.Plan
		plan.Pins = []FloorPin{}
		for _, pin := range snap.Plan.Pins {
			if !groupID.MatchString(pin.Group) || (len(pin.Point) != 2 && len(pin.Point) != 3) {
				continue
			}
			for _, ref := range pin.Refs {
				if sources[ref] == pin.Group {
					// Never forward an upstream-supplied NAS id.
					pin.LampID = ""
					if sources[pin.LampRef] == pin.Group && slices.Contains(pin.Refs, pin.LampRef) {
						pin.LampID = lamps[pin.LampRef]
					}
					pin.LampRef = ""
					pin.Refs = nil
					plan.Pins = append(plan.Pins, pin)
					break
				}
			}
		}
		// Derive the mobile version from visible data only.
		plan.Revision = ""
		content, err := json.Marshal(plan)
		if err == nil && len(content) <= 524288 && len(plan.Pins) <= 256 {
			digest := sha256.Sum256(content)
			plan.Revision = hex.EncodeToString(digest[:])
			result.Plan = &plan
		}
	}
	return result, nil
}

var floorColor = regexp.MustCompile("^[0-9a-fA-F]{6}$")

// JSON tuples contain mixed types. Reject unexpected strings, objects or URLs.
func validFloorModel(m FloorModel) bool {
	if len(m.Outline) < 3 || len(m.View) != 2 {
		return false
	}
	validNumber := func(v any) bool { n, ok := v.(float64); return ok && n >= -100000 && n <= 100000 }
	validColor := func(v any) bool { s, ok := v.(string); return ok && floorColor.MatchString(s) }
	for _, item := range m.Items {
		if len(item) != 8 || (item[0] != "b" && item[0] != "c") || !validColor(item[7]) {
			return false
		}
		for _, n := range item[1:7] {
			if !validNumber(n) {
				return false
			}
		}
	}
	for _, poly := range m.Polygons {
		if len(poly) != 5 || !validColor(poly[3]) || !validNumber(poly[1]) || !validNumber(poly[2]) || !validNumber(poly[4]) {
			return false
		}
		points, ok := poly[0].([]any)
		if !ok || len(points) < 3 || len(points) > 64 {
			return false
		}
		for _, p := range points {
			pair, ok := p.([]any)
			if !ok || len(pair) != 2 || !validNumber(pair[0]) || !validNumber(pair[1]) {
				return false
			}
		}
	}
	return true
}

func (s *Service) editFusion(ctx context.Context, a Actor, id string, req LayoutRequest, rows map[string]HAEntity) error {
	adapter, ok := s.Client.(FusionClient)
	if !ok {
		return businessError(CodeNotConfigured, "Fusion unavailable", nil)
	}
	isPublish := req.Action == "publish" || req.Action == "publish_batch"
	isApple := isPublish || req.Action == "unpublish"
	name := strings.TrimSpace(req.Name)
	if !fusionRevision.MatchString(req.Members[0].Revision) || utf8.RuneCountInString(name) > 48 ||
		strings.IndexFunc(name, unicode.IsControl) >= 0 || (req.Action == "group" || req.Action == "publish") != (name != "") ||
		(isApple && (!req.Approved || !req.Exclusive)) ||
		(isApple && req.Action != "publish_batch" && len(req.Members) > 11) ||
		(req.Action == "publish_batch" && (req.Idle != nil || req.Active != nil)) {
		return businessError(CodeInvalidArgument, "invalid Fusion edit", nil)
	}
	switch req.Action {
	case "group", "hide", "show", "reset", "split", "publish", "publish_batch", "unpublish":
	default:
		return businessError(CodeInvalidArgument, "invalid Fusion action", nil)
	}
	edit := FusionEdit{Action: req.Action, Revision: req.Members[0].Revision, Name: name, Entities: map[string]string{},
		Idle: req.Idle, Active: req.Active}
	if isApple {
		edit.Approval = &FusionApproval{Approved: req.Approved, Exclusive: req.Exclusive}
	}
	if isPublish {
		edit.Approval.Commands = make(map[string][]Command, len(req.Members))
	}
	for _, m := range req.Members {
		row, ok := rows[m.ID]
		if !ok || row.Source.RegistryID == "" || row.Source.ManagementOnly || row.Domain == "scene" || row.Domain == "script" ||
			m.Revision != edit.Revision || edit.Entities[row.EntityID] != "" {
			return businessError(CodeInvalidArgument, "Fusion source changed", nil)
		}
		if isPublish {
			grant, e := s.Permissions.Get(ctx, a.FamilyID, id, row.EntityID, a.Role, a.UserID)
			commands := bridgeCommands(row, grant.AllowedCommands)
			if commands == nil || e != nil || !grant.appliesTo(a, row) || !row.IsVisible || !grant.CanView ||
				(len(commands) > 0 && (!row.IsControllable || !grant.CanControl)) {
				return businessError(CodeForbidden, "missing permissions for Apple publication", nil)
			}
			for _, command := range commands {
				if !slices.Contains(grant.AllowedCommands, command) {
					return businessError(CodeForbidden, "missing permissions for Apple publication", nil)
				}
			}
			edit.Approval.Commands[row.EntityID] = commands
		}
		edit.Entities[row.EntityID] = sourceProof(row.EntityID, row.Source)
	}
	integration, token, err := s.integrationWithToken(ctx, a.FamilyID, id)
	if err != nil {
		return err
	}
	if err := adapter.EditFusion(ctx, integration.BaseURL, token, edit); err != nil {
		return err
	}
	return nil
}

// Only send the reviewed bridge scope, never unrelated account permissions.
// Fusion checks its live service tree against this ceiling before saving.
func bridgeCommands(row HAEntity, granted []Command) []Command {
	switch row.Domain {
	case "sensor":
		return []Command{}
	case "light", "switch":
		if !commandAllowedForEntity(row, CommandTurnOn, CommandParameters{}) ||
			!commandAllowedForEntity(row, CommandTurnOff, CommandParameters{}) {
			return nil
		}
	case "climate":
		if !grantSupportsCommand(row, CommandSetHVACMode) || !grantSupportsCommand(row, CommandSetTemperature) {
			return nil
		}
		required := []Command{CommandSetHVACMode, CommandSetTemperature}
		// HA may offer custom fan/swing modes with no HAP equivalent.
		// Fusion rejects the entire edit if an actual service exceeds this set.
		for _, command := range []Command{CommandSetFanMode, CommandSetSwingMode} {
			if grantSupportsCommand(row, command) && slices.Contains(granted, command) {
				required = append(required, command)
			}
		}
		return required
	default:
		return nil
	}
	required := []Command{CommandTurnOn, CommandTurnOff}
	if row.Domain == "light" {
		for _, c := range row.Capabilities {
			if c == "brightness" {
				required = append(required, CommandSetBrightness)
			}
			if c == string(CommandSetColorTemp) || c == string(CommandSetLightColor) {
				required = append(required, Command(c))
			}
		}
	}
	return required
}
