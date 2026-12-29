package hahttp

import (
	"encoding/json"
	"strings"
	"time"

	"github.com/momobox/backend/internal/homeassistant"
)

type stateResponse struct {
	EntityID    string         `json:"entity_id"`
	State       string         `json:"state"`
	Attributes  map[string]any `json:"attributes"`
	LastChanged time.Time      `json:"last_changed"`
	LastUpdated time.Time      `json:"last_updated"`
}

func toHAState(state stateResponse, fetchedAt time.Time) homeassistant.HAState {
	attributes := make(map[string]any, len(state.Attributes))
	for key, value := range state.Attributes {
		// Camera credentials and signed resource URLs must never leave HA.
		switch key {
		case "access_token", "token", "entity_picture", "stream_source", "stream_url", "snapshot_url":
			continue
		}
		if strings.HasPrefix(state.EntityID, "camera.") && key != "friendly_name" && key != "device_class" {
			continue
		}
		attributes[key] = value
	}
	return homeassistant.HAState{
		EntityID:   state.EntityID,
		State:      state.State,
		Attributes: attributes,
		FetchedAt:  fetchedAt,
		LastChanged: state.LastChanged,
		LastUpdated: state.LastUpdated,
	}
}

const (
	climateTemperatureRange = 2
	climateFanMode          = 8
	climateSwingMode        = 32
	lightEffect             = 4
	mediaVolumeSet          = 4
	mediaVolumeMute         = 8
	mediaVolumeStep         = 1024
)

func deriveCapabilities(domain string, attributes map[string]any) []string {
	capabilities := make([]string, 0, 6)
	appendCapability := func(values ...string) {
		capabilities = append(capabilities, values...)
	}
	features := 0
	if value := attributeFloat(attributes, "supported_features"); value != nil &&
		*value >= 0 && *value <= 1<<31-1 && float64(int(*value)) == *value {
		features = int(*value)
	}
	switch domain {
	case "light":
		appendCapability("turn_on", "turn_off", "toggle")
		dimmable := attributeFloat(attributes, "brightness") != nil
		color := false
		for _, mode := range attributeStrings(attributes, "supported_color_modes") {
			if mode != "onoff" && mode != "unknown" {
				dimmable = true
			}
			switch mode {
			case "color_temp":
				low, high := attributeFloat(attributes, "min_color_temp_kelvin"), attributeFloat(attributes, "max_color_temp_kelvin")
				if low != nil && high != nil && *low >= 1000 && *low < *high && *high <= 40000 {
					appendCapability("set_color_temp")
				}
			case "hs", "rgb", "rgbw", "rgbww", "xy":
				color = true
			}
		}
		if color {
			appendCapability("set_light_color")
		}
		if features&lightEffect != 0 && len(attributeStrings(attributes, "effect_list")) > 0 {
			appendCapability("set_light_effect")
		}
		if dimmable {
			appendCapability("brightness")
		}
	case "switch", "fan", "input_boolean":
		appendCapability("turn_on", "turn_off", "toggle")
	case "climate":
		appendCapability("turn_on", "turn_off")
		if attributeFloat(attributes, "min_temp") != nil || attributeFloat(attributes, "max_temp") != nil {
			appendCapability("temperature")
		}
		if features&climateTemperatureRange != 0 {
			appendCapability("temperature_range")
		}
		if len(attributeStrings(attributes, "hvac_modes")) > 0 {
			appendCapability("hvac_mode")
		}
		if features&climateFanMode != 0 && len(attributeStrings(attributes, "fan_modes")) > 0 {
			appendCapability("set_fan_mode")
		}
		if features&climateSwingMode != 0 && len(attributeStrings(attributes, "swing_modes")) > 0 {
			appendCapability("set_swing_mode")
		}
	case "media_player":
		appendCapability("turn_on", "turn_off", "play", "pause")
		if features&(mediaVolumeSet|mediaVolumeStep) != 0 {
			appendCapability("volume_up", "volume_down")
		}
		if features&mediaVolumeMute != 0 {
			appendCapability("volume_mute")
		}
	case "scene":
		appendCapability("activate_scene")
	case "script":
		appendCapability("run_script")
	}
	return capabilities
}

func attributeString(attributes map[string]any, key string) string {
	value, ok := attributes[key]
	if !ok {
		return ""
	}
	text, _ := value.(string)
	return text
}

func attributeStrings(attributes map[string]any, key string) []string {
	value, ok := attributes[key]
	if !ok {
		return nil
	}
	items, ok := value.([]any)
	if !ok {
		if typed, typedOK := value.([]string); typedOK {
			return append([]string(nil), typed...)
		}
		return nil
	}
	result := make([]string, 0, len(items))
	for _, item := range items {
		if text, ok := item.(string); ok && text != "" {
			result = append(result, text)
		}
	}
	return result
}

func attributeFloat(attributes map[string]any, key string) *float64 {
	value, ok := attributes[key]
	if !ok {
		return nil
	}
	switch number := value.(type) {
	case float64:
		copy := number
		return &copy
	case json.Number:
		parsed, err := number.Float64()
		if err == nil {
			return &parsed
		}
	}
	return nil
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if value != "" {
			return value
		}
	}
	return ""
}
