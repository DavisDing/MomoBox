package hahttp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/momobox/backend/internal/homeassistant"
)

const (
	defaultTimeout          = 10 * time.Second
	defaultMaxResponseBytes = int64(2 << 20)
)

// Client is a Home Assistant REST client. It never accepts a raw service name
// or service_data map; Execute translates the domain's typed invocation into a
// fixed endpoint and fixed payload fields.
type Client struct {
	registryMu       sync.Mutex
	reads            map[[32]byte]*registryRead
	httpClient       *http.Client
	maxResponseBytes int64
	now              func() time.Time
}

var _ homeassistant.HAClient = (*Client)(nil)

func New(client *http.Client) *Client {
	if client == nil {
		client = &http.Client{Transport: http.DefaultTransport}
	}
	cloned := *client
	if cloned.Transport == nil {
		cloned.Transport = http.DefaultTransport
	}
	if transport, ok := cloned.Transport.(*http.Transport); ok {
		cloned.Transport = guardedTransport(transport)
	}
	if cloned.Timeout <= 0 {
		cloned.Timeout = defaultTimeout
	}
	// Never follow redirects with an Authorization header. Home Assistant base
	// URLs are configured explicitly; a redirect must be fixed by an admin.
	cloned.CheckRedirect = func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}
	return &Client{
		reads:            make(map[[32]byte]*registryRead),
		httpClient:       &cloned,
		maxResponseBytes: defaultMaxResponseBytes,
		now:              func() time.Time { return time.Now().UTC() },
	}
}

func (c *Client) Test(ctx context.Context, baseURL, accessToken string) (homeassistant.ConnectionResult, error) {
	var config struct {
		Version string `json:"version"`
	}
	status, err := c.request(ctx, http.MethodGet, baseURL, accessToken, []string{"api", "config"}, nil, &config)
	if err != nil {
		return homeassistant.ConnectionResult{}, err
	}
	switch status {
	case http.StatusOK:
		if strings.TrimSpace(config.Version) == "" {
			return homeassistant.ConnectionResult{ErrorCode: "unavailable"}, nil
		}
		return homeassistant.ConnectionResult{Connected: true, ServerVersion: config.Version}, nil
	case http.StatusUnauthorized, http.StatusForbidden:
		return homeassistant.ConnectionResult{Connected: false, ErrorCode: "invalid_credentials"}, nil
	default:
		return homeassistant.ConnectionResult{Connected: false, ErrorCode: "unavailable"}, nil
	}
}

func (c *Client) GetState(ctx context.Context, baseURL, accessToken string, entity homeassistant.HAEntity) (homeassistant.HAState, error) {
	state, err := c.readState(ctx, baseURL, accessToken, entity)
	if err != nil {
		return homeassistant.HAState{}, err
	}
	if entity.ID != "" {
		entries, err := c.registry(ctx, baseURL, accessToken)
		if err != nil || !sameRegistration(entity, entries[entity.EntityID]) {
			return homeassistant.HAState{}, errors.New("HA source missing or changed")
		}
	}
	return state, nil
}

func (c *Client) readState(ctx context.Context, baseURL, accessToken string, entity homeassistant.HAEntity) (homeassistant.HAState, error) {
	if _, ok := entityDomain(entity.EntityID); !ok {
		return homeassistant.HAState{}, errors.New("invalid Home Assistant entity ID")
	}
	var state stateResponse
	status, err := c.request(ctx, http.MethodGet, baseURL, accessToken, []string{"api", "states", entity.EntityID}, nil, &state)
	if err != nil {
		return homeassistant.HAState{}, err
	}
	if status < 200 || status >= 300 {
		return homeassistant.HAState{}, statusError(status)
	}
	if state.EntityID != entity.EntityID {
		return homeassistant.HAState{}, errors.New("unexpected Home Assistant state identity")
	}
	return toHAState(state, c.now()), nil
}

func (c *Client) Execute(ctx context.Context, baseURL, accessToken string, invocation homeassistant.CommandInvocation) (homeassistant.CommandResult, error) {
	domain, service, payload, err := typedServiceCall(invocation)
	if err != nil {
		return homeassistant.CommandResult{}, err
	}
	var states []stateResponse
	var response any = &states
	isRoutine := invocation.Command == homeassistant.CommandActivateScene || invocation.Command == homeassistant.CommandRunScript
	if isRoutine {
		// HA acceptance is independent of any state changes returned by the
		// service. A scene or script can affect more than its own entity.
		response = nil
	}
	status, err := c.request(ctx, http.MethodPost, baseURL, accessToken, []string{"api", "services", domain, service}, payload, response)
	if err != nil {
		return homeassistant.CommandResult{}, err
	}
	if status < 200 || status >= 300 {
		if isRoutine && (status == http.StatusBadRequest || status == http.StatusUnauthorized ||
			status == http.StatusForbidden || status == http.StatusNotFound) {
			return homeassistant.CommandResult{Accepted: false}, nil
		}
		return homeassistant.CommandResult{Accepted: false}, statusError(status)
	}
	for _, state := range states {
		if state.EntityID == invocation.EntityID {
			converted := toHAState(state, c.now())
			return homeassistant.CommandResult{Accepted: true, State: &converted}, nil
		}
	}
	return homeassistant.CommandResult{Accepted: true}, nil
}

type serviceCallPayload struct {
	EntityID        string    `json:"entity_id"`
	BrightnessPct   *int      `json:"brightness_pct,omitempty"`
	Temperature     *float64  `json:"temperature,omitempty"`
	TargetTempLow   *float64  `json:"target_temp_low,omitempty"`
	TargetTempHigh  *float64  `json:"target_temp_high,omitempty"`
	HVACMode        string    `json:"hvac_mode,omitempty"`
	FanMode         *string   `json:"fan_mode,omitempty"`
	ColorTempKelvin *int      `json:"color_temp_kelvin,omitempty"`
	HSColor         []float64 `json:"hs_color,omitempty"`
	Effect          *string   `json:"effect,omitempty"`
	SwingMode       *string   `json:"swing_mode,omitempty"`
	Muted           *bool     `json:"is_volume_muted,omitempty"`
}

func typedServiceCall(invocation homeassistant.CommandInvocation) (string, string, serviceCallPayload, error) {
	domain := strings.ToLower(strings.TrimSpace(invocation.Domain))
	entityDomainValue, ok := entityDomain(invocation.EntityID)
	if !ok || domain == "" || domain != entityDomainValue {
		return "", "", serviceCallPayload{}, errors.New("Home Assistant invocation domain does not match entity ID")
	}
	payload := serviceCallPayload{EntityID: invocation.EntityID}
	parameters := invocation.Parameters
	if err := homeassistant.ValidateCommandParameters(invocation.Command, parameters); err != nil {
		return "", "", serviceCallPayload{}, err
	}
	switch invocation.Command {
	case homeassistant.CommandTurnOn:
		if !allowedDomain(domain, "light", "switch", "fan", "climate", "media_player", "input_boolean") {
			return "", "", serviceCallPayload{}, errors.New("invalid typed turn_on invocation")
		}
		return domain, "turn_on", payload, nil
	case homeassistant.CommandTurnOff:
		if !allowedDomain(domain, "light", "switch", "fan", "climate", "media_player", "input_boolean") {
			return "", "", serviceCallPayload{}, errors.New("invalid typed turn_off invocation")
		}
		return domain, "turn_off", payload, nil
	case homeassistant.CommandToggle:
		if !allowedDomain(domain, "light", "switch", "fan", "input_boolean") {
			return "", "", serviceCallPayload{}, errors.New("invalid typed toggle invocation")
		}
		return domain, "toggle", payload, nil
	case homeassistant.CommandSetBrightness:
		if domain != "light" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed set_brightness invocation")
		}
		payload.BrightnessPct = parameters.Brightness
		return "light", "turn_on", payload, nil
	case homeassistant.CommandSetTemperature:
		if domain != "climate" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed set_temperature invocation")
		}
		payload.Temperature = parameters.Temperature
		payload.TargetTempLow, payload.TargetTempHigh = parameters.TargetTempLow, parameters.TargetTempHigh
		return "climate", "set_temperature", payload, nil
	case homeassistant.CommandSetHVACMode:
		if domain != "climate" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed set_hvac_mode invocation")
		}
		payload.HVACMode = parameters.HVACMode
		return "climate", "set_hvac_mode", payload, nil
	case homeassistant.CommandSetFanMode:
		if domain != "climate" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed set_fan_mode invocation")
		}
		payload.FanMode = parameters.FanMode
		return "climate", "set_fan_mode", payload, nil
	case homeassistant.CommandSetColorTemp, homeassistant.CommandSetLightColor, homeassistant.CommandSetLightEffect:
		if domain != "light" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed light detail invocation")
		}
		payload.ColorTempKelvin, payload.HSColor, payload.Effect = parameters.ColorTempKelvin, parameters.HSColor, parameters.Effect
		return "light", "turn_on", payload, nil
	case homeassistant.CommandSetSwingMode:
		if domain != "climate" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed swing mode invocation")
		}
		payload.SwingMode = parameters.SwingMode
		return "climate", "set_swing_mode", payload, nil
	case homeassistant.CommandVolumeUp, homeassistant.CommandVolumeDown:
		if domain != "media_player" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed volume step invocation")
		}
		return "media_player", string(invocation.Command), payload, nil
	case homeassistant.CommandVolumeMute:
		if domain != "media_player" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed volume_mute invocation")
		}
		payload.Muted = parameters.Muted
		return "media_player", "volume_mute", payload, nil
	case homeassistant.CommandPlay:
		if domain != "media_player" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed play invocation")
		}
		return "media_player", "media_play", payload, nil
	case homeassistant.CommandPause:
		if domain != "media_player" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed pause invocation")
		}
		return "media_player", "media_pause", payload, nil
	case homeassistant.CommandActivateScene:
		if domain != "scene" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed activate_scene invocation")
		}
		return "scene", "turn_on", payload, nil
	case homeassistant.CommandRunScript:
		if domain != "script" {
			return "", "", serviceCallPayload{}, errors.New("invalid typed run_script invocation")
		}
		return "script", "turn_on", payload, nil
	default:
		return "", "", serviceCallPayload{}, errors.New("Home Assistant command is outside the fixed allowlist")
	}
}

func (c *Client) request(ctx context.Context, method, baseURL, accessToken string, pathSegments []string, requestBody any, responseBody any) (int, error) {
	if err := homeassistant.ValidateBaseURL(baseURL); err != nil {
		return 0, err
	}
	if err := homeassistant.ValidateAccessToken(accessToken); err != nil {
		return 0, err
	}
	endpoint, err := url.JoinPath(homeassistant.NormalizeBaseURL(baseURL), pathSegments...)
	if err != nil {
		return 0, errors.New("build Home Assistant endpoint")
	}

	var body io.Reader
	if requestBody != nil {
		encoded, encodeErr := json.Marshal(requestBody)
		if encodeErr != nil {
			return 0, fmt.Errorf("encode typed Home Assistant request: %w", encodeErr)
		}
		body = bytes.NewReader(encoded)
	}
	req, err := http.NewRequestWithContext(ctx, method, endpoint, body)
	if err != nil {
		return 0, errors.New("create Home Assistant request")
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(accessToken))
	req.Header.Set("Accept", "application/json")
	if requestBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	response, err := c.httpClient.Do(req)
	if err != nil {
		return 0, fmt.Errorf("perform Home Assistant request: %w", err)
	}
	defer response.Body.Close()
	limited := io.LimitReader(response.Body, c.maxResponseBytes+1)
	encodedResponse, err := io.ReadAll(limited)
	if err != nil {
		return 0, errors.New("read Home Assistant response")
	}
	if int64(len(encodedResponse)) > c.maxResponseBytes {
		return 0, errors.New("Home Assistant response exceeds size limit")
	}
	if responseBody != nil && response.StatusCode >= 200 && response.StatusCode < 300 && len(encodedResponse) > 0 {
		if err := json.Unmarshal(encodedResponse, responseBody); err != nil {
			return 0, errors.New("decode Home Assistant response")
		}
	}
	return response.StatusCode, nil
}

func statusError(status int) error {
	return fmt.Errorf("Home Assistant returned HTTP status %d", status)
}

func allowedDomain(actual string, allowed ...string) bool {
	for _, candidate := range allowed {
		if actual == candidate {
			return true
		}
	}
	return false
}

func entityDomain(entityID string) (string, bool) {
	if strings.TrimSpace(entityID) != entityID || strings.ContainsAny(entityID, " /\\\t\r\n") {
		return "", false
	}
	parts := strings.Split(entityID, ".")
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return "", false
	}
	for _, value := range parts {
		for _, r := range value {
			if !((r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_') {
				return "", false
			}
		}
	}
	return parts[0], true
}
