package hahttp

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"github.com/momobox/backend/internal/homeassistant"
)

const testToken = "0123456789abcdef"

func TestExecuteBrightnessUsesFixedEndpointAndTypedPayload(t *testing.T) {
	t.Parallel()
	var received map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/services/light/turn_on" {
			t.Fatalf("unexpected path: %s", r.URL.Path)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer "+testToken {
			t.Fatalf("unexpected authorization header")
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			t.Fatalf("decode request: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`[{"entity_id":"light.kitchen","state":"on","attributes":{"brightness":128}}]`))
	}))
	defer server.Close()

	brightness := 50
	client := New(server.Client())
	result, err := client.Execute(context.Background(), server.URL, testToken, homeassistant.CommandInvocation{
		EntityID: "light.kitchen",
		Domain:   "light",
		Command:  homeassistant.CommandSetBrightness,
		Parameters: homeassistant.CommandParameters{
			Brightness: &brightness,
		},
	})
	if err != nil {
		t.Fatalf("Execute returned error: %v", err)
	}
	if !result.Accepted || result.State == nil || result.State.EntityID != "light.kitchen" {
		t.Fatalf("unexpected command result: %+v", result)
	}
	if received["entity_id"] != "light.kitchen" || received["brightness_pct"] != float64(50) {
		t.Fatalf("unexpected typed payload: %#v", received)
	}
	for _, forbidden := range []string{"domain", "service", "service_data"} {
		if _, ok := received[forbidden]; ok {
			t.Fatalf("typed payload exposed forbidden key %q", forbidden)
		}
	}
}

func TestExecuteRejectsDomainMismatchWithoutNetworkCall(t *testing.T) {
	t.Parallel()
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		calls.Add(1)
	}))
	defer server.Close()

	client := New(server.Client())
	_, err := client.Execute(context.Background(), server.URL, testToken, homeassistant.CommandInvocation{
		EntityID: "light.kitchen",
		Domain:   "switch",
		Command:  homeassistant.CommandTurnOn,
	})
	if err == nil {
		t.Fatal("expected domain mismatch to be rejected")
	}
	if calls.Load() != 0 {
		t.Fatalf("invalid invocation made %d network calls", calls.Load())
	}
}

func TestExecuteSupportsOnlyFixedTypedCommandMappings(t *testing.T) {
	t.Parallel()
	brightness := 50
	temperature := 21.5
	tests := []struct {
		name        string
		invocation  homeassistant.CommandInvocation
		wantDomain  string
		wantService string
	}{
		{"turn_on", homeassistant.CommandInvocation{EntityID: "switch.kettle", Domain: "switch", Command: homeassistant.CommandTurnOn}, "switch", "turn_on"},
		{"turn_off", homeassistant.CommandInvocation{EntityID: "fan.office", Domain: "fan", Command: homeassistant.CommandTurnOff}, "fan", "turn_off"},
		{"toggle", homeassistant.CommandInvocation{EntityID: "light.hall", Domain: "light", Command: homeassistant.CommandToggle}, "light", "toggle"},
		{"brightness", homeassistant.CommandInvocation{EntityID: "light.hall", Domain: "light", Command: homeassistant.CommandSetBrightness, Parameters: homeassistant.CommandParameters{Brightness: &brightness}}, "light", "turn_on"},
		{"temperature", homeassistant.CommandInvocation{EntityID: "climate.room", Domain: "climate", Command: homeassistant.CommandSetTemperature, Parameters: homeassistant.CommandParameters{Temperature: &temperature}}, "climate", "set_temperature"},
		{"hvac", homeassistant.CommandInvocation{EntityID: "climate.room", Domain: "climate", Command: homeassistant.CommandSetHVACMode, Parameters: homeassistant.CommandParameters{HVACMode: "heat"}}, "climate", "set_hvac_mode"},
		{"play", homeassistant.CommandInvocation{EntityID: "media_player.tv", Domain: "media_player", Command: homeassistant.CommandPlay}, "media_player", "media_play"},
		{"pause", homeassistant.CommandInvocation{EntityID: "media_player.tv", Domain: "media_player", Command: homeassistant.CommandPause}, "media_player", "media_pause"},
		{"scene", homeassistant.CommandInvocation{EntityID: "scene.dinner", Domain: "scene", Command: homeassistant.CommandActivateScene}, "scene", "turn_on"},
		{"script", homeassistant.CommandInvocation{EntityID: "script.cleanup", Domain: "script", Command: homeassistant.CommandRunScript}, "script", "turn_on"},
	}
	for _, test := range tests {
		test := test
		t.Run(test.name, func(t *testing.T) {
			domain, service, _, err := typedServiceCall(test.invocation)
			if err != nil {
				t.Fatalf("typedServiceCall returned error: %v", err)
			}
			if domain != test.wantDomain || service != test.wantService {
				t.Fatalf("got %s/%s, want %s/%s", domain, service, test.wantDomain, test.wantService)
			}
		})
	}

	if _, _, _, err := typedServiceCall(homeassistant.CommandInvocation{
		EntityID: "light.hall",
		Domain:   "light",
		Command:  homeassistant.Command("raw_service"),
	}); err == nil {
		t.Fatal("expected arbitrary command to be rejected")
	}
}

func TestFanAndVolumeUseFixedTypedActions(t *testing.T) {
	fanMode := "Low Noise"
	unmuted := false
	tests := []struct {
		command    homeassistant.Command
		entity     string
		domain     string
		parameters homeassistant.CommandParameters
		payload    string
	}{
		{homeassistant.CommandSetFanMode, "climate.room", "climate",
			homeassistant.CommandParameters{FanMode: &fanMode},
			`{"entity_id":"climate.room","fan_mode":"Low Noise"}`},
		{homeassistant.CommandVolumeUp, "media_player.tv", "media_player",
			homeassistant.CommandParameters{}, `{"entity_id":"media_player.tv"}`},
		{homeassistant.CommandVolumeDown, "media_player.tv", "media_player",
			homeassistant.CommandParameters{}, `{"entity_id":"media_player.tv"}`},
		{homeassistant.CommandVolumeMute, "media_player.tv", "media_player",
			homeassistant.CommandParameters{Muted: &unmuted},
			`{"entity_id":"media_player.tv","is_volume_muted":false}`},
	}
	for _, test := range tests {
		t.Run(string(test.command), func(t *testing.T) {
			invocation := homeassistant.CommandInvocation{
				EntityID: test.entity, Domain: test.domain, Command: test.command,
				Parameters: test.parameters,
			}
			domain, service, payload, err := typedServiceCall(invocation)
			if err != nil {
				t.Fatal(err)
			}
			body, err := json.Marshal(payload)
			if err != nil || domain != test.domain || service != string(test.command) || string(body) != test.payload {
				t.Fatalf("wrong typed HA call: %s/%s %s (%v)", domain, service, body, err)
			}
			invocation.EntityID = "light.room"
			invocation.Domain = "light"
			if _, _, _, err := typedServiceCall(invocation); err == nil {
				t.Fatal("typed action accepted for the wrong entity domain")
			}
		})
	}
}

func TestDeriveMediaVolumeCapabilitiesFromFeatures(t *testing.T) {
	for _, features := range []float64{0, 4, 8, 1024, 1032} {
		caps := deriveCapabilities("media_player", map[string]any{"supported_features": features})
		steps := int(features)&(4|1024) != 0
		mute := int(features)&8 != 0
		if contains(caps, "volume_up") != steps || contains(caps, "volume_down") != steps ||
			contains(caps, "volume_mute") != mute {
			t.Fatalf("features %v produced %v", features, caps)
		}
	}
}

func TestDeviceDetailDiscoveryAndFixedTypedPayloads(t *testing.T) {
	kelvin, effect, swing := 4200, "Warm Pulse", "vertical"
	tests := []struct {
		command homeassistant.Command
		domain, service, body string
		parameters homeassistant.CommandParameters
	}{
		{homeassistant.CommandSetColorTemp, "light", "turn_on", `{"entity_id":"light.test","color_temp_kelvin":4200}`,
			homeassistant.CommandParameters{ColorTempKelvin: &kelvin}},
		{homeassistant.CommandSetLightColor, "light", "turn_on", `{"entity_id":"light.test","hs_color":[120,80]}`,
			homeassistant.CommandParameters{HSColor: []float64{120, 80}}},
		{homeassistant.CommandSetLightEffect, "light", "turn_on", `{"entity_id":"light.test","effect":"Warm Pulse"}`,
			homeassistant.CommandParameters{Effect: &effect}},
		{homeassistant.CommandSetSwingMode, "climate", "set_swing_mode", `{"entity_id":"climate.test","swing_mode":"vertical"}`,
			homeassistant.CommandParameters{SwingMode: &swing}},
	}
	attrs := map[string]map[string]any{
		"light": {"supported_color_modes": []any{"rgb", "color_temp"},
			"min_color_temp_kelvin": 2200.0, "max_color_temp_kelvin": 6500.0,
			"supported_features": 4.0, "effect_list": []any{effect}},
		"climate": {"supported_features": 32.0, "swing_modes": []any{"off", swing}},
	}
	for _, tc := range tests {
		t.Run(string(tc.command), func(t *testing.T) {
			if !slices.Contains(deriveCapabilities(tc.domain, attrs[tc.domain]), string(tc.command)) ||
				slices.Contains(deriveCapabilities(tc.domain, nil), string(tc.command)) {
				t.Fatal("capability must require actual advertised attributes")
			}
			invocation := homeassistant.CommandInvocation{EntityID: tc.domain + ".test",
				Domain: tc.domain, Command: tc.command, Parameters: tc.parameters}
			domain, service, payload, err := typedServiceCall(invocation)
			body, marshalErr := json.Marshal(payload)
			if err != nil || marshalErr != nil || domain != tc.domain || service != tc.service || string(body) != tc.body {
				t.Fatalf("unexpected typed action %s/%s %s (%v, %v)", domain, service, body, err, marshalErr)
			}
			invocation.Parameters.HVACMode = "auto"
			if _, _, _, err := typedServiceCall(invocation); err == nil {
				t.Fatal("mixed command parameters accepted")
			}
		})
	}
}

func TestTypedTemperatureRangePayload(t *testing.T) {
	low, high := 20.0, 27.5
	domain, service, payload, err := typedServiceCall(homeassistant.CommandInvocation{
		EntityID: "climate.room", Domain: "climate", Command: homeassistant.CommandSetTemperature,
		Parameters: homeassistant.CommandParameters{TargetTempLow: &low, TargetTempHigh: &high},
	})
	body, marshalErr := json.Marshal(payload)
	if err != nil || marshalErr != nil || domain != "climate" || service != "set_temperature" ||
		string(body) != `{"entity_id":"climate.room","target_temp_low":20,"target_temp_high":27.5}` {
		t.Fatalf("invalid temperature range call: %s/%s %s (%v, %v)", domain, service, body, err, marshalErr)
	}
}

func TestConnectionRequiresHAConfig(t *testing.T) {
	for _, tc := range []struct {
		status    int
		body      string
		connected bool
		code      string
	}{
		{200, `{"version":"2026.12.3"}`, true, ""},
		{200, "", false, "unavailable"},
		{200, `{}`, false, "unavailable"},
		{401, "unauthorized", false, "invalid_credentials"},
		{403, "forbidden", false, "invalid_credentials"},
		{503, "", false, "unavailable"},
	} {
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet || r.URL.RequestURI() != "/api/config" ||
				r.Header.Get("Authorization") != "Bearer "+testToken {
				t.Error("unexpected HA configuration request")
			}
			w.WriteHeader(tc.status)
			_, _ = w.Write([]byte(tc.body))
		}))
		result, err := New(server.Client()).Test(context.Background(), server.URL, testToken)
		server.Close()
		if err != nil || result.Connected != tc.connected || result.ErrorCode != tc.code {
			t.Fatalf("status %d: result=%+v err=%v", tc.status, result, err)
		}
	}
}

func TestClientDoesNotFollowRedirectWithAuthorization(t *testing.T) {
	t.Parallel()
	var targetCalls atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		targetCalls.Add(1)
	}))
	defer target.Close()
	redirect := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL, http.StatusTemporaryRedirect)
	}))
	defer redirect.Close()

	client := New(redirect.Client())
	result, err := client.Test(context.Background(), redirect.URL, testToken)
	if err != nil {
		t.Fatalf("Test returned error: %v", err)
	}
	if result.Connected || result.ErrorCode != "unavailable" {
		t.Fatalf("unexpected redirect result: %+v", result)
	}
	if targetCalls.Load() != 0 {
		t.Fatalf("redirect target received %d calls", targetCalls.Load())
	}
}

func TestDiscoverBuildsSafeTypedEntities(t *testing.T) {
	t.Parallel()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/websocket" {
			t.Errorf("unexpected path: %s", r.URL.Path)
			return
		}
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
		defer cancel()
		var auth map[string]string
		if wsjson.Write(ctx, conn, map[string]string{"type": "auth_required"}) != nil ||
			wsjson.Read(ctx, conn, &auth) != nil || auth["type"] != "auth" || auth["access_token"] != testToken ||
			wsjson.Write(ctx, conn, map[string]string{"type": "auth_ok"}) != nil {
			t.Error("discovery authentication failed")
			return
		}
		for i, reply := range []struct{ kind, body string }{
			{"config/entity_registry/list", `[{"id":"room-ac","entity_id":"climate.room"},{"id":"stable","entity_id":"light.kitchen","device_id":"device-1","platform":"test","config_entry_id":"cfg"}]`},
			{"config/device_registry/list", `[{"id":"device-1","name":"Ceiling Light","area_id":"room","manufacturer":"Acme","model":"One"}]`},
			{"config/area_registry/list", `[{"area_id":"room","name":"Kitchen"}]`},
			{"get_states", `[
  {"entity_id":"light.kitchen","state":"on","attributes":{"friendly_name":"Kitchen","brightness":128,"device_id":"wrong","device_name":"wrong"}},
  {"entity_id":"climate.room","state":"heat","attributes":{"friendly_name":"Room","min_temp":16,"max_temp":30,"hvac_modes":["off","heat"],"supported_features":8,"fan_modes":["auto","Low Noise"]}},
  {"entity_id":"switch.unregistered","state":"off","attributes":{}},
  {"entity_id":"bad entity","state":"unknown","attributes":{}}
]`},
		} {
			var request struct {
				ID   int    `json:"id"`
				Type string `json:"type"`
			}
			if wsjson.Read(ctx, conn, &request) != nil || request.ID != i+1 || request.Type != reply.kind {
				t.Errorf("unexpected discovery request: %+v", request)
				return
			}
			if err := wsjson.Write(ctx, conn, map[string]any{
				"id": request.ID, "type": "result", "success": true, "result": json.RawMessage(reply.body),
			}); err != nil {
				t.Error(err)
				return
			}
		}
	}))
	defer server.Close()

	client := New(server.Client())
	client.now = func() time.Time { return time.Date(2026, 9, 20, 12, 0, 0, 0, time.UTC) }
	discovery, err := client.Discover(context.Background(), server.URL, testToken)
	if err != nil {
		t.Fatalf("Discover returned error: %v", err)
	}
	if len(discovery.Devices) != 1 || len(discovery.Entities) != 2 {
		t.Fatalf("unexpected discovery: %+v", discovery)
	}
	light := discovery.Entities[0]
	if light.Source.RegistryID != "stable" || light.Source.DeviceName != "Ceiling Light" ||
		light.Source.Manufacturer != "Acme" || light.Source.Model != "One" ||
		light.HADeviceID != "device-1" || light.AreaName != "Kitchen" || discovery.Entities[1].HADeviceID != "" {
		t.Fatalf("wrong registry association: %+v", discovery)
	}
	if !contains(discovery.Entities[0].Capabilities, "brightness") {
		t.Fatalf("light capabilities missing brightness: %#v", discovery.Entities[0].Capabilities)
	}
	if discovery.Entities[1].TemperatureMin == nil || *discovery.Entities[1].TemperatureMin != 16 {
		t.Fatalf("climate minimum temperature not decoded")
	}
	climate := discovery.Entities[1]
	if !contains(climate.Capabilities, "set_fan_mode") || len(climate.FanModes) != 2 || climate.FanModes[1] != "Low Noise" {
		t.Fatalf("climate fan modes not preserved: %+v", climate)
	}
}

func TestErrorsNeverContainAccessToken(t *testing.T) {
	t.Parallel()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`not-json`))
	}))
	defer server.Close()

	client := New(server.Client())
	_, err := client.GetState(context.Background(), server.URL, testToken, homeassistant.HAEntity{EntityID: "light.kitchen"})
	if err == nil {
		t.Fatal("expected decoding error")
	}
	if strings.Contains(err.Error(), testToken) {
		t.Fatal("error leaked Home Assistant access token")
	}
}

func contains(values []string, target string) bool {
	for _, value := range values {
		if value == target {
			return true
		}
	}
	return false
}

func TestDiscoveryRejectsAmbiguousRegistryAndExcludesMaintenance(t *testing.T) {
	entries := []registeredEntity{{ID: "one", EntityID: "switch.reset"}, {ID: "one", EntityID: "switch.safe"}}
	states := []stateResponse{{EntityID: "switch.reset", State: "on"}, {EntityID: "switch.safe", State: "off"}}
	if _, err := joinRegistry(entries, nil, nil, states); err == nil {
		t.Fatal("ambiguous identity accepted")
	}
	entries[1].ID = "two"
	joined, err := joinRegistry(entries, nil, nil, states)
	if err != nil || len(joined.Entities) != 2 || !joined.Entities[0].Source.ManagementOnly || joined.Entities[1].Source.ManagementOnly {
		t.Fatalf("maintenance filtering: %#v, %v", joined, err)
	}
	entries[1].DeviceID = "water"
	for _, name := range []string{"恒温水壶", "Water boiler", "Keep warm"} {
		joined, err = joinRegistry(entries, []registeredDevice{{ID: "water", Name: name}}, nil, states)
		if err != nil || len(joined.Entities) != 2 || len(joined.Entities[1].Capabilities) != 0 {
			t.Fatalf("generic switch on %s exposed controls: %#v, %v", name, joined, err)
		}
	}
	state := toHAState(stateResponse{EntityID: "camera.test", Attributes: map[string]any{
		"access_token": "private", "entity_picture": "private", "unknown": "private",
	}}, time.Now())
	if len(state.Attributes) != 0 {
		t.Fatal("camera attributes leaked")
	}
}

func TestHouseholdDiscoveryFixture(t *testing.T) {
	data, err := os.ReadFile("../../../../tests/homekit_fusion/household.json")
	if err != nil {
		t.Fatal(err)
	}
	var sample []struct {
		Name string
		Entities []string
	}
	if err := json.Unmarshal(data, &sample); err != nil {
		t.Fatal(err)
	}
	var entries []registeredEntity
	var devices []registeredDevice
	var states []stateResponse
	for _, group := range sample {
		devices = append(devices, registeredDevice{ID: group.Name, Name: group.Name})
		for _, address := range group.Entities {
			entries = append(entries, registeredEntity{ID: "registry-" + address, EntityID: address, DeviceID: group.Name})
			states = append(states, stateResponse{EntityID: address, State: "off"})
		}
	}
	result, err := joinRegistry(entries, devices, nil, states)
	if err != nil || len(result.Devices) != 9 || len(result.Entities) != 29 {
		t.Fatalf("invalid fixture discovery: %v", err)
	}
	for _, row := range result.Entities {
		if row.HADeviceID != row.Source.DeviceName || row.Source.ManagementOnly != (row.EntityID == "button.factory_reset") {
			t.Fatalf("bad association: %+v", row)
		}
		if (row.HADeviceID == "摄像头" || strings.Contains(row.HADeviceID, "壶")) && len(row.Capabilities) != 0 {
			t.Fatalf("sensitive source was writable: %+v", row)
		}
	}
}
func TestWriteSnapshotRechecksIdentityDeviceAndCurrentNames(t *testing.T) {
	entity := homeassistant.HAEntity{EntityID: "switch.safe", Domain: "switch",
		Source: homeassistant.SourceMetadata{RegistryID: "reg", DeviceRegistryID: "dev", Platform: "demo", ConfigEntry: "cfg"}}
	entry := registeredEntity{ID: "reg", EntityID: entity.EntityID, DeviceID: "dev", Platform: "demo", ConfigEntry: "cfg"}
	device := registeredDevice{ID: "dev", Name: "Desk"}
	state := homeassistant.HAState{EntityID: entity.EntityID, State: "off", FetchedAt: time.Now()}
	if _, err := verifyWriteSnapshot(entity, []registeredEntity{entry}, []registeredDevice{device}, state); err != nil {
		t.Fatal(err)
	}
	if sameRegistration(homeassistant.HAEntity{}, registeredEntity{}) {
		t.Fatal("two missing identities compared equal")
	}
	for _, scenario := range []string{"missing", "replaced", "disabled", "hidden", "device disabled",
		"device missing", "device renamed", "friendly name", "registry name", "platform", "config", "management"} {
		t.Run(scenario, func(t *testing.T) {
			row, dev, live := entry, device, state
			switch scenario {
			case "missing":
				row.EntityID = "switch.other"
			case "replaced":
				row.ID = "new"
			case "disabled":
				row.Disabled = "user"
			case "hidden":
				row.Hidden = "user"
			case "device disabled":
				dev.Disabled = "user"
			case "device missing":
				dev.ID = "other"
			case "device renamed":
				dev.UserName = "燃气阀"
			case "friendly name":
				live.Attributes = map[string]any{"friendly_name": "恢复出厂设置"}
			case "registry name":
				row.Name = "Restart"
			case "platform":
				row.Platform = "other"
			case "config":
				row.ConfigEntry = "other"
			case "management":
				row.Category = "diagnostic"
			}
			if _, err := verifyWriteSnapshot(entity, []registeredEntity{row}, []registeredDevice{dev}, live); err == nil {
				t.Fatal("changed source accepted")
			}
		})
	}
}
