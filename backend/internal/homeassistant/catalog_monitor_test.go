package homeassistant

import "testing"

func TestAutomaticCatalogRefreshDoesNotReplaceSources(t *testing.T) {
	light := HAEntity{EntityID: "light.bed", Domain: "light", Source: SourceMetadata{
		RegistryID: "lamp", DeviceRegistryID: "bedside", Platform: "xiaomi_home", ConfigEntry: "entry",
	}, Capabilities: []string{"turn_on", "turn_off"}}
	improved := light
	improved.Capabilities = append([]string{}, "turn_on", "turn_off", "brightness", "set_color_temp")
	sensor := HAEntity{EntityID: "sensor.power", Domain: "sensor", Source: SourceMetadata{RegistryID: "meter"}}
	integration := Integration{ID: "ha"}
	for _, scenario := range []struct {
		name string
		next []HAEntity
		ok   bool
	}{
		{"capability update", []HAEntity{improved}, true},
		{"new source", []HAEntity{improved, sensor}, true},
		{"partial snapshot", []HAEntity{sensor}, false},
		{"source changed at same address", []HAEntity{{EntityID: light.EntityID, Domain: light.Domain,
			Source: SourceMetadata{RegistryID: "other"}}}, false},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			before := []HAEntity{light}
			plan := DiscoveryPlan(integration, nil, nil, before, scenario.next)
			if got := canAutoSyncCatalog(before, scenario.next, plan); got != scenario.ok {
				t.Fatalf("automatic refresh = %v, plan %+v", got, plan)
			}
		})
	}
}
