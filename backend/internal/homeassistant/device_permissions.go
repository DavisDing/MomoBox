package homeassistant

import (
	"context"
	"strings"
)

// A single entity edit and a whole-device edit use the same transaction.
type DevicePermissionStore interface {
	SaveDevicePermissions(context.Context, Actor, []PermissionRequest) error
}

func (s *Service) UpdateDevicePermissions(ctx context.Context, actor Actor, requests []PermissionRequest) error {
	if err := validateActor(actor); err != nil {
		return err
	}
	if !actor.Role.CanManagePermissions() {
		return businessError(CodeForbidden, "only owner or admin can modify Home Assistant permissions", nil)
	}
	if len(requests) == 0 || len(requests) > 150 {
		return businessError(CodeInvalidArgument, "select between 1 and 150 device functions", nil)
	}
	target := requests[0]
	if !validateUUIDLike(target.IntegrationID) || (target.UserID != "" && !validateUUIDLike(target.UserID)) ||
		!target.Role.Valid() {
		return businessError(CodeInvalidArgument, "invalid permission target", nil)
	}
	seen := make(map[string]bool, len(requests))
	for _, req := range requests {
		if req.IntegrationID != target.IntegrationID || req.UserID != target.UserID ||
			req.Role != target.Role || !validateUUIDLike(req.EntityRowID) || seen[req.EntityRowID] ||
			(req.CanControl && (!req.CanView || len(req.AllowedCommands) == 0)) ||
			(!req.CanControl && len(req.AllowedCommands) != 0) {
			return businessError(CodeInvalidArgument, "invalid or repeated device function", nil)
		}
		seen[req.EntityRowID] = true
	}
	store, ok := s.Permissions.(DevicePermissionStore)
	if !ok {
		return businessError(CodeNotConfigured, "device permission storage unavailable", nil)
	}
	return store.SaveDevicePermissions(ctx, actor, requests)
}

// ResolveDevicePermission validates an edit against the locked catalog row.
func ResolveDevicePermission(actor Actor, req PermissionRequest, entity HAEntity) (EntityPermission, error) {
	if entity.FamilyID != actor.FamilyID || entity.IntegrationID != req.IntegrationID || entity.ID != req.EntityRowID {
		return EntityPermission{}, businessError(CodeNotFound, "Home Assistant entity was not found", nil)
	}
	if err := validateEntityID(req.EntityID); err != nil {
		return EntityPermission{}, err
	}
	if entity.EntityID != req.EntityID ||
		((req.CanView || req.CanControl) && (!entity.IsVisible || strings.TrimSpace(entity.Source.RegistryID) == "")) ||
		(req.CanControl && (!entity.IsControllable || entity.Source.ManagementOnly)) {
		return EntityPermission{}, businessError(CodeForbidden, "device function cannot receive this grant", nil)
	}
	for _, command := range req.AllowedCommands {
		if !grantSupportsCommand(entity, command) {
			return EntityPermission{}, businessError(CodeInvalidCommand, "device capability changed, refresh permissions", nil)
		}
	}
	return EntityPermission{
		UserID: req.UserID, EntityRowID: entity.ID, FamilyID: actor.FamilyID,
		IntegrationID: entity.IntegrationID, EntityID: entity.EntityID, Role: req.Role,
		CanView: req.CanView, CanControl: req.CanControl,
		AllowedCommands: append([]Command(nil), req.AllowedCommands...),
	}, nil
}

// Reuse command capability rules with a value that is inside this entity's
// current advertised range. Actual command arguments are still checked live.
func grantSupportsCommand(entity HAEntity, command Command) bool {
	p := CommandParameters{}
	switch command {
	case CommandSetBrightness:
		if entity.Domain != "light" {
			return false
		}
		value := 1
		p.Brightness = &value
	case CommandSetTemperature:
		value := 20.0
		if entity.TemperatureMin != nil && value < *entity.TemperatureMin {
			value = *entity.TemperatureMin
		}
		if entity.TemperatureMax != nil && value > *entity.TemperatureMax {
			value = *entity.TemperatureMax
		}
		p.Temperature = &value
		if commandAllowedForEntity(entity, command, p) {
			return true
		}
		p.Temperature = nil
		p.TargetTempLow, p.TargetTempHigh = &value, &value
	case CommandSetHVACMode:
		if len(entity.HVACModes) > 0 {
			p.HVACMode = entity.HVACModes[0]
		}
	case CommandSetFanMode:
		if len(entity.FanModes) > 0 {
			p.FanMode = &entity.FanModes[0]
		}
	case CommandVolumeMute:
		value := false
		p.Muted = &value
	}
	return commandAllowedForEntity(entity, command, p)
}
