package homeassistant

import (
	"context"
	"errors"
	"testing"
	"time"
)

type memoryExecutionRepo struct {
	value       CommandExecution
	exists      bool
	completeErr error
}

func (r *memoryExecutionRepo) Begin(_ context.Context, _, _, fingerprint string) (CommandExecution, bool, error) {
	if r.exists {
		return r.value, false, nil
	}
	r.exists = true
	r.value = CommandExecution{Status: "pending", Fingerprint: fingerprint}
	return r.value, true, nil
}
func (r *memoryExecutionRepo) Complete(_ context.Context, _, _, _ string, value CommandExecution) error {
	if r.completeErr != nil {
		return r.completeErr
	}
	r.value = value
	return nil
}

func TestExecutionLedgerReplaysReceiptAfterAuditOrSyncFailure(t *testing.T) {
	integration := contractIntegration("f", "i")
	entity := contractEntity("f", "i", "light.kitchen")
	service, _, _, _, audit, _, client := contractService(integration, entity, contractPermission("f", "i", entity.EntityID, RoleMember, CommandTurnOn))
	ledger := &memoryExecutionRepo{}
	service.Executions = ledger
	actor := Actor{FamilyID: "f", UserID: "u", Role: RoleMember, DeviceID: "d"}
	request := CommandRequest{RequestID: contractRequestID, Command: CommandTurnOn}
	audit.err = errors.New("audit unavailable")
	if _, err := service.ExecuteCommand(context.Background(), actor, "i", entity.EntityID, request); err == nil {
		t.Fatal("expected audit failure after external execution")
	}
	audit.err = nil
	receipt, err := service.ExecuteCommand(context.Background(), actor, "i", entity.EntityID, request)
	if err != nil || !receipt.Accepted || client.executeCalls != 1 || len(audit.logs) != 1 {
		t.Fatalf("retry repeated external command: %#v %v calls=%d", receipt, err, client.executeCalls)
	}
	request.Command = CommandTurnOff
	// Make this second command legal so the test reaches identity comparison.
	service.Permissions.(*contractPermissionRepo).items[permissionKey("f", "i", entity.EntityID, RoleMember)] = contractPermission("f", "i", entity.EntityID, RoleMember, CommandTurnOn, CommandTurnOff)
	if _, err := service.ExecuteCommand(context.Background(), actor, "i", entity.EntityID, request); businessCode(t, err) != CodeRequestReuse || client.executeCalls != 1 {
		t.Fatalf("changed request reused ledger: %v", err)
	}
}
func TestUnknownOrUnpersistedExecutionIsNeverAutomaticallyResent(t *testing.T) {
	for _, test := range []string{"timeout", "receipt failure"} {
		t.Run(test, func(t *testing.T) {
			integration := contractIntegration("f", "i")
			entity := contractEntity("f", "i", "light.kitchen")
			service, _, _, _, _, _, client := contractService(integration, entity, contractPermission("f", "i", entity.EntityID, RoleMember, CommandTurnOn))
			ledger := &memoryExecutionRepo{}
			service.Executions = ledger
			if test == "timeout" {
				client.executeErr = context.DeadlineExceeded
			} else {
				ledger.completeErr = errors.New("DB commit failed")
			}
			actor := Actor{FamilyID: "f", UserID: "u", Role: RoleMember}
			request := CommandRequest{RequestID: contractRequestID, Command: CommandTurnOn}
			for i := 0; i < 2; i++ {
				if _, err := service.ExecuteCommand(context.Background(), actor, "i", entity.EntityID, request); businessCode(t, err) != CodeCommandUnknown {
					t.Fatalf("expected unknown: %v", err)
				}
			}
			if client.executeCalls != 1 {
				t.Fatal("unknown execution resent")
			}
		})
	}
}
func TestUntrustedOrCrossIntegrationEventsAreRejected(t *testing.T) {
	actor := Actor{FamilyID: "f", UserID: "u", Role: RoleOwner}
	service := &Service{}
	event := HAEvent{IntegrationID: "i", EntityID: "light.kitchen", ApplianceRunID: "run1", Domain: "light", State: "completed"}
	for _, ctx := range []context.Context{context.Background(), TrustedEventContext(context.Background(), "other", "i"), TrustedEventContext(context.Background(), "f", "other")} {
		if _, err := service.ProcessHAEvent(ctx, actor, event); businessCode(t, err) != CodeForbidden {
			t.Fatalf("untrusted event accepted: %v", err)
		}
	}
}

func TestSceneRequiresExplicitGrantForCurrentRole(t *testing.T) {
	integration := contractIntegration("family", "ha")
	entity := contractEntity("family", integration.ID, "scene.goodnight")
	entity.Domain = "scene"
	ownerGrant := contractPermission("family", integration.ID, entity.EntityID, RoleOwner, CommandActivateScene)
	memberGrant := contractPermission("family", integration.ID, entity.EntityID, RoleMember, CommandActivateScene)
	memberGrant.CanView = false
	service, _, _, permissions, _, _, client := contractService(integration, entity, ownerGrant, memberGrant)
	service.Executions = &memoryExecutionRepo{}
	actor := Actor{UserID: "member", FamilyID: "family", Role: RoleMember}
	request := CommandRequest{RequestID: contractRequestID, Command: CommandActivateScene}
	ctx := context.Background()
	if _, err := service.ExecuteCommand(ctx, actor, integration.ID, entity.EntityID, request); businessCode(t, err) != CodeForbidden || client.executeCalls != 0 {
		t.Fatalf("scene was allowed without view permission: %v", err)
	}
	key := permissionKey(actor.FamilyID, integration.ID, entity.EntityID, actor.Role)
	memberGrant.CanView = true
	memberGrant.AllowedCommands = []Command{CommandTurnOn}
	permissions.items[key] = memberGrant
	if _, err := service.ExecuteCommand(ctx, actor, integration.ID, entity.EntityID, request); businessCode(t, err) != CodeForbidden || client.executeCalls != 0 {
		t.Fatalf("scene activation borrowed another role's command grant: %v", err)
	}
	memberGrant.AllowedCommands = []Command{CommandActivateScene}
	permissions.items[key] = memberGrant
	for i := 0; i < 2; i++ {
		receipt, err := service.ExecuteCommand(ctx, actor, integration.ID, entity.EntityID, request)
		if err != nil || !receipt.Accepted || receipt.State != nil || client.executeCalls != 1 {
			t.Fatalf("unexpected scene receipt: %#v, %v", receipt, err)
		}
	}
}

func TestHAURLRejectsMetadataButAllowsLANAndLoopback(t *testing.T) {
	for _, url := range []string{"http://169.254.169.254", "http://[::ffff:169.254.169.254]", "http://100.100.100.200", "http://[fd00:ec2::254]", "http://metadata.google.internal", "http://0.0.0.0"} {
		if err := ValidateBaseURL(url); err == nil {
			t.Fatalf("metadata URL accepted %q", url)
		}
	}
	for _, url := range []string{"http://192.168.1.20:8123", "http://127.0.0.1:8123", "http://ha.local:8123", "https://[fd00::20]:8123"} {
		if err := ValidateBaseURL(url); err != nil {
			t.Fatalf("legitimate HA deployment rejected %q: %v", url, err)
		}
	}
}

func TestLightEffectRequiresCurrentOptionAndCommandGrant(t *testing.T) {
	integration := contractIntegration("family", "ha")
	entity := contractEntity(integration.FamilyID, integration.ID, "light.bedside")
	entity.Capabilities = append(entity.Capabilities, string(CommandSetLightEffect))
	grant := contractPermission(entity.FamilyID, integration.ID, entity.EntityID, RoleMember, CommandSetLightEffect)
	service, _, _, permissions, audit, _, client := contractService(integration, entity, grant)
	actor := Actor{UserID: "member", FamilyID: entity.FamilyID, Role: RoleMember}
	key := permissionKey(actor.FamilyID, integration.ID, entity.EntityID, actor.Role)
	effect := "Sunset"
	request := CommandRequest{RequestID: contractRequestID, Command: CommandSetLightEffect,
		Parameters: CommandParameters{Effect: &effect}}
	options := []any{"Reading"}
	revokeDuringRead := false
	now := time.Date(2026, 12, 29, 0, 0, 0, 0, time.UTC)
	client.verify = func(HAEntity) (HAState, error) {
		if revokeDuringRead {
			revoked := grant
			revoked.AllowedCommands = nil
			permissions.items[key] = revoked
		}
		return HAState{EntityID: entity.EntityID, State: "on", FetchedAt: now,
			Attributes: map[string]any{"effect_list": options}}, nil
	}
	service.Now = func() time.Time { return now }
	ctx := context.Background()
	if _, err := service.ExecuteCommand(ctx, actor, integration.ID, entity.EntityID, request); businessCode(t, err) != CodeUnsupportedCommand || client.executeCalls != 0 {
		t.Fatalf("removed effect reached HA: %v", err)
	}
	options = append(options, effect)
	revokeDuringRead = true
	if _, err := service.ExecuteCommand(ctx, actor, integration.ID, entity.EntityID, request); businessCode(t, err) != CodeForbidden || client.executeCalls != 0 {
		t.Fatalf("revoked effect reached HA: %v", err)
	}
	revokeDuringRead = false
	permissions.items[key] = grant
	receipt, err := service.ExecuteCommand(ctx, actor, integration.ID, entity.EntityID, request)
	if err != nil || !receipt.Accepted || client.executeCalls != 1 || len(audit.logs) != 3 {
		t.Fatalf("granted live effect did not execute once: %#v %v calls=%d audits=%d", receipt, err, client.executeCalls, len(audit.logs))
	}
}
func TestTemperatureRangeRequiresOrderedPairAndLiveCapability(t *testing.T) {
	low, high := 20.0, 27.0
	request := CommandParameters{TargetTempLow: &low, TargetTempHigh: &high}
	row := HAEntity{Domain: "climate", IsControllable: true, Capabilities: []string{"temperature_range"}}
	state := HAState{State: "heat_cool", Attributes: map[string]any{
		"min_temp": 16.0, "max_temp": 30.0, "target_temp_step": 0.5, "supported_features": 2.0,
	}}
	if err := ValidateCommandParameters(CommandSetTemperature, request); err != nil ||
		!commandAllowedForEntity(row, CommandSetTemperature, request) ||
		!allowsLiveDeviceDetail(CommandSetTemperature, request, state) {
		t.Fatalf("supported range rejected: %v", err)
	}
	for _, invalid := range []CommandParameters{
		{TargetTempLow: &low}, {TargetTempLow: &high, TargetTempHigh: &low},
		{Temperature: &low, TargetTempLow: &low, TargetTempHigh: &high},
	} {
		if ValidateCommandParameters(CommandSetTemperature, invalid) == nil {
			t.Fatalf("invalid temperature request accepted: %+v", invalid)
		}
	}
	high = 26.2
	if allowsLiveDeviceDetail(CommandSetTemperature, request, state) {
		t.Fatal("temperature outside the reported step accepted")
	}
	high = 27
	state.State = "cool"
	if allowsLiveDeviceDetail(CommandSetTemperature, request, state) {
		t.Fatal("range accepted in single-setpoint mode")
	}
}
