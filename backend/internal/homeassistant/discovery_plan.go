package homeassistant

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"sort"
)

// DiscoveryPlan is shared by preview and the transaction that commits it.
// Only existing row versions enter the digest. New IDs and live readings do not.
func DiscoveryPlan(integration Integration, previousDevices, devices []HADevice, before, after []HAEntity) DiscoveryDTO {
	type device struct {
		Name, Room, Manufacturer, Model string
		Enabled                         bool
	}
	describeDevices := func(items []HADevice) map[string]device {
		result := make(map[string]device, len(items))
		for _, d := range items {
			result[d.HADeviceID] = device{d.Name, d.AreaName, d.Manufacturer, d.Model, d.Enabled}
		}
		return result
	}
	type descriptor struct {
		Entity, Name, Room, Domain string
		Visible, Controllable      bool
		Source                     SourceMetadata
		Capabilities               []string
		FanModes, Modes            []string
		Min, Max                   *float64
	}
	describe := func(items []HAEntity) map[string]descriptor {
		result := make(map[string]descriptor)
		for _, item := range items {
			result[item.EntityID] = descriptor{
				item.EntityID, item.Name, item.AreaName, item.Domain, item.IsVisible, item.IsControllable, item.Source,
				append([]string(nil), item.Capabilities...), append([]string(nil), item.FanModes...),
				append([]string(nil), item.HVACModes...), item.TemperatureMin, item.TemperatureMax,
			}
		}
		return result
	}
	old, next := describe(before), describe(after)
	prior, proposed := describeDevices(previousDevices), describeDevices(devices)
	versions := make(map[string]any)
	for _, item := range before {
		versions["entity:"+item.EntityID] = []any{item.ID, item.UpdatedAt.UTC(), item.Layout.Revision}
	}
	for _, d := range previousDevices {
		versions["device:"+d.HADeviceID] = []any{d.ID, d.UpdatedAt.UTC()}
	}
	snapshot, err := json.Marshal([]any{
		integration.ID, integration.BaseURL, sha256.Sum256(integration.AccessTokenCiphertext),
		len(previousDevices), len(devices), len(before), len(after),
		versions, old, next, prior, proposed,
	})
	if err != nil {
		return DiscoveryDTO{}
	}
	digest := sha256.Sum256(snapshot)
	plan := DiscoveryDTO{IntegrationID: integration.ID, Devices: len(devices), Entities: len(after), Revision: hex.EncodeToString(digest[:])}
	add := func(action string, item descriptor) {
		plan.Changes = append(plan.Changes, DiscoveryChange{action, item.Entity, item.Name, item.Source.DeviceName, item.Room})
	}
	for id, item := range next {
		prev, exists := old[id]
		if !exists {
			add("add", item)
		} else {
			a, _ := json.Marshal(prev)
			b, _ := json.Marshal(item)
			if string(a) != string(b) {
				add("update", item)
			}
		}
	}
	for id, item := range old {
		if _, exists := next[id]; !exists {
			add("remove", item)
		}
	}
	// Surface device-only changes (for example a device area overridden by
	// each entity), without inventing an entity address.
	deviceChange := func(action string, d device) {
		plan.Changes = append(plan.Changes, DiscoveryChange{Action: action, Name: d.Name, Area: d.Room})
	}
	for id, d := range proposed {
		if prev, ok := prior[id]; !ok {
			deviceChange("add", d)
		} else if prev != d {
			deviceChange("update", d)
		}
	}
	for id, d := range prior {
		if _, ok := proposed[id]; !ok {
			deviceChange("remove", d)
		}
	}
	sort.Slice(plan.Changes, func(i, j int) bool {
		a, b := plan.Changes[i], plan.Changes[j]
		if a.EntityID != b.EntityID {
			return a.EntityID < b.EntityID
		}
		if a.Name != b.Name {
			return a.Name < b.Name
		}
		if a.Area != b.Area {
			return a.Area < b.Area
		}
		return a.Action < b.Action
	})
	return plan
}
