package homeassistant

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"slices"
	"strings"
	"time"
)

// The client selects only reviewed row IDs. Neither service names nor arbitrary
// command lists are accepted from an assistant proposal.
type GrantRequest struct {
	Operation     string   `json:"operation"`
	IntegrationID string   `json:"integration_id"`
	UserID        string   `json:"user_id"`
	Revision      string   `json:"revision,omitempty"`
	IDs           []string `json:"ids,omitempty"`
	Access        string   `json:"access,omitempty"`
	// Supplied only by the NAS, never decoded from the assistant or phone.
	connection *Integration
	fusion     *FusionSnapshot
}

// Membership identity participates in the revision but stays on the NAS.
type GrantTarget struct {
	UserID       string    `json:"user_id"`
	Nickname     string    `json:"nickname"`
	Email        string    `json:"email"`
	Role         Role      `json:"role"`
	MembershipID string    `json:"-"`
	JoinedAt     time.Time `json:"-"`
}

type GrantFeature struct {
	ID       string    `json:"id"`
	EntityID string    `json:"entity_id"`
	Name     string    `json:"name"`
	Card     string    `json:"card"`
	Device   string    `json:"device"`
	Area     string    `json:"area"`
	View     bool      `json:"view"`
	Control  bool      `json:"control"`
	Commands []Command `json:"commands"`
}

type GrantResult struct {
	Target   *GrantTarget   `json:"target,omitempty"`
	Revision string         `json:"revision,omitempty"`
	Features []GrantFeature `json:"features,omitempty"`
	Applied  int            `json:"applied"`
}

type GrantStore interface {
	ReviewGrants(context.Context, Actor, GrantRequest) (GrantResult, error)
}

func (s *Service) ReviewGrants(ctx context.Context, actor Actor, req GrantRequest) (GrantResult, error) {
	if err := validateActor(actor); err != nil {
		return GrantResult{}, err
	}
	if !actor.Role.CanManagePermissions() {
		return GrantResult{}, businessError(CodeForbidden, "only owner or admin may review grants", nil)
	}
	if err := validateIntegrationID(req.IntegrationID); err != nil {
		return GrantResult{}, err
	}
	preview := req.Operation == "preview" && req.Revision == "" && len(req.IDs) == 0 && req.Access == ""
	apply := req.Operation == "apply" && len(req.Revision) == 64 && len(req.IDs) > 0 && len(req.IDs) <= 150 &&
		(req.Access == "view" || req.Access == "control")
	if !validateUUIDLike(req.UserID) || !validateUUIDLike(req.IntegrationID) || (!preview && !apply) {
		return GrantResult{}, businessError(CodeInvalidArgument, "invalid grant review", nil)
	}
	store, ok := s.Permissions.(GrantStore)
	if !ok {
		return GrantResult{}, businessError(CodeNotConfigured, "grant storage unavailable", nil)
	}
	if client, ok := s.Client.(FusionClient); ok {
		// Read outside the database transaction on both preview and apply.
		integration, token, err := s.integrationWithToken(ctx, actor.FamilyID, req.IntegrationID)
		if err != nil {
			return GrantResult{}, err
		}
		snapshot, err := client.ReadFusion(ctx, integration.BaseURL, token, false)
		if err != nil || (snapshot != nil && !fusionRevision.MatchString(snapshot.Revision)) {
			return GrantResult{}, businessError(CodeIntegrationUnavailable, "cannot verify Fusion layout", nil)
		}
		req.connection, req.fusion = &integration, snapshot
	}
	return store.ReviewGrants(ctx, actor, req)
}

// The assistant only grants routine commands. Use the device card for the full list.
func grantCommands(e HAEntity) []Command {
	commands := []Command{}
	if !e.IsControllable {
		return commands
	}
	switch e.Domain {
	case "light", "switch", "input_boolean", "fan", "climate", "media_player":
	default:
		return commands
	}
	for _, c := range []Command{CommandTurnOn, CommandTurnOff, CommandToggle} {
		if commandAllowedForEntity(e, c, CommandParameters{}) {
			commands = append(commands, c)
		}
	}
	switch e.Domain {
	case "light":
		if slices.Contains(e.Capabilities, "brightness") {
			commands = append(commands, CommandSetBrightness)
		}
	case "climate":
		if slices.Contains(e.Capabilities, "temperature") || slices.Contains(e.Capabilities, "temperature_control") ||
			slices.Contains(e.Capabilities, "temperature_range") {
			commands = append(commands, CommandSetTemperature)
		}
		if len(e.HVACModes) > 0 && (slices.Contains(e.Capabilities, "hvac_mode") || slices.Contains(e.Capabilities, "hvac_modes")) {
			commands = append(commands, CommandSetHVACMode)
		}
	case "media_player":
		for _, c := range []Command{CommandPlay, CommandPause} {
			if commandAllowedForEntity(e, c, CommandParameters{}) {
				commands = append(commands, c)
			}
		}
	}
	return commands
}

// PlanGrants runs on one database snapshot. The revision binds the reviewing
// principal, connection, grouping, registered sources and effective account permissions.
// Live state is neither part of the review nor returned to the caller.
func PlanGrants(actor Actor, req GrantRequest, target GrantTarget, integration Integration, entities []HAEntity, permissions []EntityPermission) (GrantResult, []EntityPermission, error) {
	if !actor.valid() || !actor.Role.CanManagePermissions() || !target.Role.Valid() ||
		target.UserID == "" || req.UserID != target.UserID || target.MembershipID == "" ||
		integration.ID != req.IntegrationID || integration.FamilyID != actor.FamilyID || !integration.Enabled || integration.Status == IntegrationDisabled {
		return GrantResult{}, nil, businessError(CodeForbidden, "grant review unavailable", nil)
	}
	if req.connection != nil && !sameActiveConnection(integration, *req.connection) {
		return GrantResult{}, nil, businessError(CodeNotConfigured, "HA connection changed", nil)
	}
	current := make(map[string]EntityPermission)
	for _, p := range permissions {
		if p.Role != target.Role || p.FamilyID != actor.FamilyID || p.IntegrationID != integration.ID {
			continue
		}
		if p.UserID == target.UserID || (p.UserID == "" && current[p.EntityRowID].UserID == "") {
			current[p.EntityRowID] = p
		}
	}
	result := GrantResult{Target: &target}
	sources := make(map[string]SourceMetadata)
	layouts := make(map[string]DeviceLayout)
	byID := make(map[string]GrantFeature)
	// Changes to allowed modes or the temperature range change the scope
	// of a command even when the command name itself stays the same.
	capabilities := make(map[string][]any)
	for _, e := range entities {
		if e.FamilyID != actor.FamilyID || e.IntegrationID != integration.ID || e.ID == "" ||
			!e.IsVisible || e.Source.ManagementOnly || strings.TrimSpace(e.Source.RegistryID) == "" ||
			e.Domain == "scene" || e.Domain == "script" {
			continue
		}
		if req.fusion != nil {
			row, ok := req.fusion.Entities[e.EntityID]
			if !ok || !groupID.MatchString(row.Group) || row.Proof != sourceProof(e.EntityID, e.Source) {
				continue
			}
			e.Layout = DeviceLayout{Group: row.Group, Name: row.Name, Hidden: row.Hidden, Revision: req.fusion.Revision}
			e.AreaName = row.Area
		}
		if e.Layout.Hidden {
			continue
		}
		key, name := "entity/"+e.ID, e.Name
		if e.Layout.Group != "" {
			key, name = "group/"+e.Layout.Group, e.Layout.Name
		} else if e.DeviceID != "" {
			key, name = "device/"+e.DeviceID, e.Source.DeviceName
		}
		if name == "" {
			name = e.Name
		}
		p := current[e.ID]
		f := GrantFeature{ID: e.ID, EntityID: e.EntityID, Name: e.Name, Card: key, Device: name,
			Area: e.AreaName, View: p.CanView, Commands: grantCommands(e)}
		f.Control = p.CanView && p.CanControl && len(f.Commands) > 0 &&
			!slices.ContainsFunc(f.Commands, func(c Command) bool { return !slices.Contains(p.AllowedCommands, c) })
		result.Features = append(result.Features, f)
		byID[e.ID], sources[e.ID], layouts[e.ID] = f, e.Source, e.Layout
		capabilities[e.ID] = []any{e.Domain, e.IsControllable, e.Capabilities, e.HVACModes, e.TemperatureMin, e.TemperatureMax}
	}
	data, err := json.Marshal([]any{actor, target, target.MembershipID, target.JoinedAt, integration.ID, integration.BaseURL,
		sha256.Sum256(integration.AccessTokenCiphertext), sources, layouts, capabilities, byID, current})
	if err != nil {
		return GrantResult{}, nil, err
	}
	hash := sha256.Sum256(data)
	result.Revision = hex.EncodeToString(hash[:])
	if req.Operation == "preview" {
		return result, nil, nil
	}
	if req.Operation != "apply" || result.Revision != req.Revision || len(req.IDs) == 0 || len(req.IDs) > 150 ||
		(req.Access != "view" && req.Access != "control") {
		return GrantResult{}, nil, businessError(CodeInvalidArgument, "review permissions again", nil)
	}
	updates := make([]EntityPermission, 0, len(req.IDs))
	for _, id := range req.IDs {
		f, ok := byID[id]
		delete(byID, id)
		control := req.Access == "control" && len(f.Commands) > 0
		if !ok || (f.View && (!control || f.Control)) {
			return GrantResult{}, nil, businessError(CodeInvalidArgument, "invalid or repeated grant target", nil)
		}
		p := EntityPermission{EntityRowID: id, EntityID: f.EntityID, IntegrationID: integration.ID,
			FamilyID: actor.FamilyID, Role: target.Role, UserID: target.UserID, CanView: true, CanControl: control}
		if existing := current[id]; existing.CanView && existing.CanControl {
			p.CanControl = true
			p.AllowedCommands = slices.Clone(existing.AllowedCommands)
		}
		if control {
			for _, command := range f.Commands {
				if !slices.Contains(p.AllowedCommands, command) {
					p.AllowedCommands = append(p.AllowedCommands, command)
				}
			}
		}
		updates = append(updates, p)
	}
	return GrantResult{Applied: len(updates)}, updates, nil
}
