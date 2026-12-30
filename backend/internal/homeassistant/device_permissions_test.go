package homeassistant

import (
	"context"
	"testing"
)

func TestDevicePermissionResolvesCurrentRegisteredCapabilities(t *testing.T) {
	ctx := context.Background()
	actor := Actor{UserID: "owner", FamilyID: "home", Role: RoleOwner}
	light := HAEntity{ID: "light-row", FamilyID: actor.FamilyID, IntegrationID: "ha", EntityID: "light.bed",
		Domain: "light", IsVisible: true, IsControllable: true, Source: SourceMetadata{RegistryID: "lamp"},
		Capabilities: []string{"turn_on", "turn_off", "brightness", "set_color_temp"}}
	request := PermissionRequest{EntityRowID: light.ID, IntegrationID: "ha", EntityID: light.EntityID,
		Role: RoleMember, CanView: true, CanControl: true,
		AllowedCommands: []Command{CommandTurnOn, CommandTurnOff, CommandSetBrightness, CommandSetColorTemp}}
	result, err := ResolveDevicePermission(ctx, actor, request, light)
	if err != nil || !result.CanControl || len(result.AllowedCommands) != 4 || result.EntityRowID != light.ID {
		t.Fatalf("light grant = %+v, %v", result, err)
	}
	replaced := light
	replaced.ID = "replacement"
	if _, err := ResolveDevicePermission(ctx, actor, request, replaced); err == nil {
		t.Fatal("old request granted a new source at the same address")
	}
	limited := light
	limited.Capabilities = light.Capabilities[:3]
	if _, err := ResolveDevicePermission(ctx, actor, request, limited); err == nil {
		t.Fatal("grant accepted a command no longer supported")
	}
	sensor := HAEntity{ID: "temperature-row", FamilyID: actor.FamilyID, IntegrationID: "ha",
		EntityID: "sensor.room", Domain: "sensor", IsVisible: true, Source: SourceMetadata{RegistryID: "temp"}}
	request.EntityRowID, request.EntityID = sensor.ID, sensor.EntityID
	request.CanControl, request.AllowedCommands = false, nil
	result, err = ResolveDevicePermission(ctx, actor, request, sensor)
	if err != nil || !result.CanView || result.CanControl || len(result.AllowedCommands) != 0 {
		t.Fatalf("view-only grant = %+v, %v", result, err)
	}
}
