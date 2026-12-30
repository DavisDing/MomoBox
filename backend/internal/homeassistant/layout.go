package homeassistant

import (
	"context"
	"strings"
	"unicode"
	"unicode/utf8"
)

// SourceMetadata is an allowlist. Raw HA registry options and credentials are never stored.
type SourceMetadata struct {
	DeviceRegistryID string `json:"device_registry_id,omitempty"`
	RegistryID       string `json:"registry_id,omitempty"`
	Platform         string `json:"platform,omitempty"`
	ConfigEntry      string `json:"config_entry,omitempty"`
	DeviceName       string `json:"device_name,omitempty"`
	Manufacturer     string `json:"manufacturer,omitempty"`
	Model            string `json:"model,omitempty"`
	DeviceClass      string `json:"device_class,omitempty"`
	Unit             string `json:"unit,omitempty"`
	ManagementOnly   bool   `json:"management_only,omitempty"`
}

type DeviceLayout struct {
	Group    string `json:"group,omitempty"`
	Name     string `json:"name,omitempty"`
	Hidden   bool   `json:"hidden,omitempty"`
	Revision string `json:"revision,omitempty"`
}

// The entity endpoint still carries the standalone layout when Fusion owns
// the active cards. Its aliases must respect the same visibility boundary.
func protectLayoutNames(family string, catalog []HAEntity, visible []EntityDTO) {
	type key struct{ integration, group string }
	missing := make(map[key]int)
	for _, row := range catalog {
		if row.FamilyID == family && row.Layout.Group != "" {
			missing[key{row.IntegrationID, row.Layout.Group}]++
		}
	}
	names := make(map[key]string)
	for _, row := range visible {
		if row.Layout.Group == "" || row.Layout.Hidden || row.Source.ManagementOnly {
			continue
		}
		k := key{row.IntegrationID, row.Layout.Group}
		missing[k]--
		name := strings.TrimSpace(row.Name)
		if name == "" {
			name = row.EntityID
		}
		if names[k] == "" || name < names[k] {
			names[k] = name
		}
	}
	for i, row := range visible {
		k := key{row.IntegrationID, row.Layout.Group}
		if missing[k] > 0 {
			visible[i].Layout.Name = names[k]
		}
	}
}

type LayoutMember struct {
	ID       string `json:"id"`
	Revision string `json:"revision"`
}

type LayoutRequest struct {
	Approved  bool           `json:"approved,omitempty"`
	Exclusive bool           `json:"exclusive,omitempty"`
	Idle      *float64       `json:"idle_w,omitempty"`
	Active    *float64       `json:"active_w,omitempty"`
	Action    string         `json:"action"`
	Name      string         `json:"name"`
	Members   []LayoutMember `json:"members"`
}

type LayoutStore interface {
	SaveLayouts(context.Context, string, string, map[string]DeviceLayout, map[string]string) error
}

type DiscoveryStore interface {
	ReplaceDiscovery(context.Context, Integration, []HADevice, []HAEntity, string) error
}

func (s *Service) ChangeLayout(ctx context.Context, actor Actor, integrationID string, request LayoutRequest) error {
	if err := validateActor(actor); err != nil {
		return err
	}
	if !actor.Role.CanManageIntegration() {
		return businessError(CodeForbidden, "only owner or admin may arrange devices", nil)
	}
	if err := validateIntegrationID(integrationID); err != nil {
		return err
	}
	name := strings.TrimSpace(request.Name)
	if len(request.Members) == 0 || len(request.Members) > 150 || utf8.RuneCountInString(name) > 64 ||
		strings.IndexFunc(name, unicode.IsControl) >= 0 || (request.Action == "group" || request.Action == "publish") != (name != "") {
		return businessError(CodeInvalidArgument, "invalid device selection or name", nil)
	}
	entities, err := s.Entities.List(ctx, actor.FamilyID, integrationID)
	if err != nil {
		return err
	}
	byID := make(map[string]HAEntity)
	for _, entity := range entities {
		if entity.FamilyID == actor.FamilyID && entity.IntegrationID == integrationID {
			byID[entity.ID] = entity
		}
	}
	if strings.HasPrefix(request.Members[0].Revision, "fusion-") {
		return s.editFusion(ctx, actor, integrationID, request, byID)
	}
	if adapter, ok := s.Client.(FusionClient); ok {
		integration, token, err := s.integrationWithToken(ctx, actor.FamilyID, integrationID)
		if err != nil {
			return err
		}
		snap, err := adapter.ReadFusion(ctx, integration.BaseURL, token, false)
		if err != nil || snap != nil {
			return businessError(CodeInvalidArgument, "refresh Fusion before editing", nil)
		}
	}
	store, ok := s.Entities.(LayoutStore)
	if !ok {
		return businessError(CodeNotConfigured, "device layout storage unavailable", nil)
	}
	updates := make(map[string]DeviceLayout)
	expected := make(map[string]string)
	group := newID()
	for _, member := range request.Members {
		entity, found := byID[member.ID]
		if _, duplicate := updates[member.ID]; duplicate || !found || entity.Layout.Revision != member.Revision {
			return businessError(CodeInvalidArgument, "device selection changed, refresh and retry", nil)
		}
		layout := entity.Layout
		switch request.Action {
		case "group":
			if entity.Source.ManagementOnly || entity.Domain == "scene" || entity.Domain == "script" {
				return businessError(CodeInvalidArgument, "management and routine entities cannot be grouped", nil)
			}
			layout.Group, layout.Name = group, name
		case "split":
			layout.Group, layout.Name = newID(), entity.Name
		case "hide":
			layout.Hidden = true
		case "show":
			layout.Hidden = false
		case "reset":
			layout = DeviceLayout{}
		default:
			return businessError(CodeInvalidArgument, "invalid layout action", nil)
		}
		layout.Revision = newID()
		updates[member.ID], expected[member.ID] = layout, member.Revision
	}
	return store.SaveLayouts(ctx, actor.FamilyID, integrationID, updates, expected)
}
