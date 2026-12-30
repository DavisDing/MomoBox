package hahttp

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"regexp"
	"strings"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"github.com/momobox/backend/internal/homeassistant"
)

type registeredEntity struct {
	ID          string `json:"id"`
	EntityID    string `json:"entity_id"`
	DeviceID    string `json:"device_id"`
	AreaID      string `json:"area_id"`
	Category    string `json:"entity_category"`
	Hidden      string `json:"hidden_by"`
	Disabled    string `json:"disabled_by"`
	Platform    string `json:"platform"`
	ConfigEntry string `json:"config_entry_id"`
	Name        string `json:"name"`
	Original    string `json:"original_name"`
}

type registeredDevice struct {
	ID           string `json:"id"`
	Name         string `json:"name"`
	UserName     string `json:"name_by_user"`
	AreaID       string `json:"area_id"`
	Model        string `json:"model"`
	Manufacturer string `json:"manufacturer"`
	Disabled     string `json:"disabled_by"`
}

type registeredArea struct {
	ID   string `json:"area_id"`
	Name string `json:"name"`
}

func registryRequest(ctx context.Context, conn *websocket.Conn, id int, command string, dst any) error {
	if err := wsjson.Write(ctx, conn, map[string]any{"id": id, "type": command}); err != nil {
		return errors.New("send HA registry request")
	}
	var reply struct {
		ID      int             `json:"id"`
		Type    string          `json:"type"`
		Success bool            `json:"success"`
		Result  json.RawMessage `json:"result"`
	}
	if err := wsjson.Read(ctx, conn, &reply); err != nil || reply.ID != id || reply.Type != "result" ||
		!reply.Success || len(reply.Result) == 0 || reply.Result[0] != '[' || json.Unmarshal(reply.Result, dst) != nil {
		return errors.New("incomplete HA registry snapshot")
	}
	return nil
}

var maintenanceName = regexp.MustCompile("(?i)reset|factory|reboot|restart|firmware|restore_default|重置|复位|恢复默认|恢复出厂|重启|固件升级")

var sensitiveControl = regexp.MustCompile("(?i)camera|surveillance|kettle|heater|cooking|door_lock|gas_valve|water[ _-]?boiler|keep[ _-]?warm|摄像|监控|门锁|燃气|水壶|养生壶|加热|保温|烧水|烹饪")

// Discover uses one finite session. No new long-lived subscription is created.
// Never replace a working catalog with a partially authorized registry read.
func (c *Client) Discover(ctx context.Context, baseURL, token string) (homeassistant.Discovery, error) {
	ctx, cancel := context.WithTimeout(ctx, defaultTimeout)
	defer cancel()
	conn, err := c.openSession(ctx, baseURL, token)
	if err != nil {
		return homeassistant.Discovery{}, err
	}
	defer conn.CloseNow()
	var entries []registeredEntity
	var devices []registeredDevice
	var areas []registeredArea
	var states []stateResponse
	for i, request := range []struct {
		kind string
		dst  any
	}{
		{"config/entity_registry/list", &entries},
		{"config/device_registry/list", &devices},
		{"config/area_registry/list", &areas},
		{"get_states", &states},
	} {
		if err := registryRequest(ctx, conn, i+1, request.kind, request.dst); err != nil {
			return homeassistant.Discovery{}, err
		}
	}
	if len(states) == 0 {
		return homeassistant.Discovery{}, errors.New("empty HA states snapshot")
	}
	return joinRegistry(entries, devices, areas, states)
}

func joinRegistry(entries []registeredEntity, devices []registeredDevice, areas []registeredArea, states []stateResponse) (homeassistant.Discovery, error) {
	var out homeassistant.Discovery
	byEntity := make(map[string]registeredEntity)
	byDevice := make(map[string]registeredDevice)
	byArea := make(map[string]string)
	seen := make(map[string]bool)
	for _, row := range entries {
		if strings.TrimSpace(row.ID) == "" || row.EntityID == "" || byEntity[row.EntityID].ID != "" || seen[row.ID] {
			return out, errors.New("ambiguous HA registry identity")
		}
		seen[row.ID] = true
		byEntity[row.EntityID] = row
	}
	for _, row := range devices {
		if row.ID == "" || byDevice[row.ID].ID != "" {
			return out, errors.New("ambiguous HA device identity")
		}
		byDevice[row.ID] = row
	}
	for _, row := range areas {
		if _, exists := byArea[row.ID]; row.ID == "" || exists {
			return out, errors.New("ambiguous HA area identity")
		}
		byArea[row.ID] = row.Name
	}
	used := make(map[string]bool)
	seen = make(map[string]bool)
	for _, state := range states {
		domain, ok := entityDomain(state.EntityID)
		if !ok {
			continue
		}
		if seen[state.EntityID] {
			return homeassistant.Discovery{}, errors.New("duplicate HA state")
		}
		seen[state.EntityID] = true
		entry, registered := byEntity[state.EntityID]
		if !registered {
			// An entity address alone cannot safely carry a persistent grant.
			continue
		}
		device := byDevice[entry.DeviceID]
		if entry.Disabled != "" || device.Disabled != "" {
			continue
		}
		if entry.DeviceID != "" && device.ID == "" {
			return homeassistant.Discovery{}, errors.New("unresolved HA device reference")
		}
		deviceName := firstNonEmpty(device.UserName, device.Name)
		if device.ID != "" && !used[device.ID] {
			used[device.ID] = true
			out.Devices = append(out.Devices, homeassistant.DiscoveredDevice{
				HADeviceID: device.ID, Name: firstNonEmpty(deviceName, device.ID),
				Manufacturer: device.Manufacturer, Model: device.Model, AreaName: byArea[device.AreaID],
			})
		}
		a := state.Attributes
		name := firstNonEmpty(attributeString(a, "friendly_name"), entry.Original, state.EntityID)
		restricted := entry.Category != "" || entry.Hidden != "" || maintenanceName.MatchString(
			strings.Join([]string{state.EntityID, name, entry.Name, entry.Original}, " "))
		capabilities := deriveCapabilities(domain, a)
		if (domain == "switch" || domain == "input_boolean") &&
			sensitiveControl.MatchString(strings.Join([]string{state.EntityID, name, entry.Name, entry.Original, deviceName, device.Name, device.Model}, " ")) {
			capabilities = []string{}
		}
		out.Entities = append(out.Entities, homeassistant.DiscoveredEntity{
			Source: homeassistant.SourceMetadata{
				DeviceRegistryID: entry.DeviceID, RegistryID: entry.ID, Platform: entry.Platform, ConfigEntry: entry.ConfigEntry,
				DeviceName: deviceName, Manufacturer: device.Manufacturer, Model: device.Model,
				DeviceClass: attributeString(a, "device_class"), Unit: attributeString(a, "unit_of_measurement"),
				ManagementOnly: restricted,
			},
			EntityID: state.EntityID, Domain: domain, HADeviceID: device.ID, Name: name,
			AreaName: firstNonEmpty(byArea[entry.AreaID], byArea[device.AreaID]),
			Capabilities: capabilities, HVACModes: attributeStrings(a, "hvac_modes"),
			FanModes: attributeStrings(a, "fan_modes"), TemperatureMin: attributeFloat(a, "min_temp"),
			TemperatureMax: attributeFloat(a, "max_temp"), CurrentState: state.State,
		})
	}
	if len(out.Entities) == 0 {
		return homeassistant.Discovery{}, errors.New("no usable HA entities")
	}
	return out, nil
}

// Only overlapping reads with identical credentials share a snapshot. Neither
// completed results nor credentials are retained between refreshes.
type registryRead struct {
	done    chan struct{}
	entries map[string]registeredEntity
	err     error
}

func (c *Client) registry(ctx context.Context, baseURL, token string) (map[string]registeredEntity, error) {
	key := sha256.Sum256([]byte(baseURL + "\x00" + token))
	read := &registryRead{done: make(chan struct{}), entries: make(map[string]registeredEntity)}
	c.registryMu.Lock()
	if active := c.reads[key]; active != nil {
		c.registryMu.Unlock()
		select {
		case <-active.done:
			return active.entries, active.err
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	c.reads[key] = read
	c.registryMu.Unlock()
	defer func() {
		c.registryMu.Lock()
		delete(c.reads, key)
		close(read.done)
		c.registryMu.Unlock()
	}()
	ctx, cancel := context.WithTimeout(ctx, defaultTimeout)
	defer cancel()
	conn, err := c.openSession(ctx, baseURL, token)
	if err != nil {
		read.err = err
		return nil, err
	}
	defer conn.CloseNow()
	var entries []registeredEntity
	read.err = registryRequest(ctx, conn, 1, "config/entity_registry/list", &entries)
	if read.err != nil {
		return nil, read.err
	}
	for _, item := range entries {
		if strings.TrimSpace(item.ID) == "" || item.EntityID == "" || read.entries[item.EntityID].ID != "" {
			read.err = errors.New("ambiguous HA source")
			return nil, read.err
		}
		read.entries[item.EntityID] = item
	}
	return read.entries, nil
}

func sameRegistration(entity homeassistant.HAEntity, item registeredEntity) bool {
	src := entity.Source
	return strings.TrimSpace(src.RegistryID) != "" && item.ID == src.RegistryID && item.EntityID == entity.EntityID &&
		item.DeviceID == src.DeviceRegistryID && item.Platform == src.Platform &&
		item.ConfigEntry == src.ConfigEntry && item.Disabled == ""
}

// Writes never reuse an in-flight read. Match the current REST state against the
// registry and run the same classification as discovery before dispatch.
func (c *Client) VerifySource(ctx context.Context, baseURL, token string, entity homeassistant.HAEntity) (homeassistant.HAState, error) {
	ctx, cancel := context.WithTimeout(ctx, defaultTimeout)
	defer cancel()
	conn, err := c.openSession(ctx, baseURL, token)
	if err != nil {
		return homeassistant.HAState{}, err
	}
	defer conn.CloseNow()
	var entries []registeredEntity
	var devices []registeredDevice
	if err := registryRequest(ctx, conn, 1, "config/entity_registry/list", &entries); err != nil {
		return homeassistant.HAState{}, err
	}
	if err := registryRequest(ctx, conn, 2, "config/device_registry/list", &devices); err != nil {
		return homeassistant.HAState{}, err
	}
	state, err := c.readState(ctx, baseURL, token, entity)
	if err != nil {
		return homeassistant.HAState{}, err
	}
	return verifyWriteSnapshot(entity, entries, devices, state)
}

func verifyWriteSnapshot(entity homeassistant.HAEntity, entries []registeredEntity, devices []registeredDevice, state homeassistant.HAState) (homeassistant.HAState, error) {
	snapshot, err := joinRegistry(entries, devices, nil, []stateResponse{{
		EntityID: state.EntityID, State: state.State, Attributes: state.Attributes,
	}})
	if err != nil || len(snapshot.Entities) != 1 {
		return homeassistant.HAState{}, errors.New("HA registration unavailable")
	}
	live := snapshot.Entities[0]
	src := live.Source
	if live.EntityID != entity.EntityID || live.Domain != entity.Domain || src.ManagementOnly ||
		len(live.Capabilities) == 0 || src.RegistryID == "" || src.RegistryID != entity.Source.RegistryID ||
		src.DeviceRegistryID != entity.Source.DeviceRegistryID || src.Platform != entity.Source.Platform ||
		src.ConfigEntry != entity.Source.ConfigEntry {
		return homeassistant.HAState{}, errors.New("HA source changed, review discovery")
	}
	return state, nil
}
