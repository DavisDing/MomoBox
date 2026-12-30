package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/momobox/backend/internal/auth"
	homeassistant "github.com/momobox/backend/internal/homeassistant"
)

type contractHAVerifier struct { claims auth.AccessTokenClaims; err error }
func (v contractHAVerifier) Verify(string, time.Time) (auth.AccessTokenClaims, error) { return v.claims, v.err }

type contractHAHTTPService struct {
	probe homeassistant.ConnectionProbe
	create homeassistant.IntegrationDTO
	createErr error
	catalog []homeassistant.EntityDTO
	commandCalls int
	lastCommand homeassistant.CommandRequest
	lastActor homeassistant.Actor
}
func (s *contractHAHTTPService) CreateIntegration(context.Context, homeassistant.Actor, homeassistant.AddIntegrationRequest) (homeassistant.IntegrationDTO, error) { return s.create, s.createErr }
func (*contractHAHTTPService) ListIntegrations(context.Context, homeassistant.Actor) ([]homeassistant.IntegrationDTO, error) { return nil, nil }
func (*contractHAHTTPService) UpdateIntegration(context.Context, homeassistant.Actor, string, homeassistant.UpdateIntegrationRequest) (homeassistant.IntegrationDTO, error) { return homeassistant.IntegrationDTO{}, nil }
func (*contractHAHTTPService) DeleteIntegration(context.Context, homeassistant.Actor, string) error { return nil }
func (*contractHAHTTPService) TestIntegration(context.Context, homeassistant.Actor, string) (homeassistant.ConnectionTestDTO, error) { return homeassistant.ConnectionTestDTO{}, nil }
func (*contractHAHTTPService) Discover(context.Context, homeassistant.Actor, string) (homeassistant.DiscoveryDTO, error) { return homeassistant.DiscoveryDTO{}, nil }
func (*contractHAHTTPService) ReviewDiscovery(context.Context, homeassistant.Actor, string, *string) (homeassistant.DiscoveryDTO, error) { return homeassistant.DiscoveryDTO{}, nil }
func (*contractHAHTTPService) ListEntities(context.Context, homeassistant.Actor, string, bool) ([]homeassistant.EntityDTO, error) { return nil, nil }
func (s *contractHAHTTPService) ChangeLayout(_ context.Context, actor homeassistant.Actor, _ string, _ homeassistant.LayoutRequest) error {
	s.lastActor = actor
	return nil
}

func (s *contractHAHTTPService) ListEntityCatalog(context.Context, homeassistant.Actor, string) ([]homeassistant.EntityDTO, error) { return s.catalog, nil }
func (*contractHAHTTPService) GetState(context.Context, homeassistant.Actor, string, string) (homeassistant.StateDTO, error) { return homeassistant.StateDTO{}, nil }
func (s *contractHAHTTPService) ExecuteCommand(_ context.Context, actor homeassistant.Actor, _ string, _ string, request homeassistant.CommandRequest) (homeassistant.CommandDTO, error) { s.commandCalls++; s.lastCommand = request; s.lastActor = actor; return homeassistant.CommandDTO{}, nil }
func (s *contractHAHTTPService) ReviewGrants(_ context.Context, actor homeassistant.Actor, req homeassistant.GrantRequest) (homeassistant.GrantResult, error) {
	s.lastActor = actor
	return homeassistant.GrantResult{Applied: len(req.IDs)}, nil
}

func (*contractHAHTTPService) ListPermissions(context.Context, homeassistant.Actor) ([]homeassistant.PermissionDTO, error) { return nil, nil }
func (*contractHAHTTPService) ListConsumableGroups(context.Context, homeassistant.Actor) ([]homeassistant.ConsumableGroup, error) { return nil, nil }
func (*contractHAHTTPService) ListConsumableRecipes(context.Context, homeassistant.Actor) ([]homeassistant.ConsumableRecipe, error) { return nil, nil }
func (*contractHAHTTPService) SaveConsumableGroup(context.Context, homeassistant.Actor, homeassistant.ConsumableGroup) (homeassistant.ConsumableGroup, error) { return homeassistant.ConsumableGroup{}, nil }
func (*contractHAHTTPService) SaveConsumableRecipe(context.Context, homeassistant.Actor, homeassistant.ConsumableRecipe) (homeassistant.ConsumableRecipe, error) { return homeassistant.ConsumableRecipe{}, nil }
func (*contractHAHTTPService) ListLinkageRules(context.Context, homeassistant.Actor) ([]homeassistant.LinkageRule, error) { return nil, nil }
func (*contractHAHTTPService) SaveLinkageRule(context.Context, homeassistant.Actor, homeassistant.LinkageRule) (homeassistant.LinkageRule, error) { return homeassistant.LinkageRule{}, nil }
func (*contractHAHTTPService) ListLinkageSuggestions(context.Context, homeassistant.Actor, homeassistant.LinkageSuggestionStatus) ([]homeassistant.LinkageSuggestion, error) { return nil, nil }
func (*contractHAHTTPService) ProcessHAEvent(context.Context, homeassistant.Actor, homeassistant.HAEvent) (homeassistant.EventProcessResult, error) { return homeassistant.EventProcessResult{}, nil }
func (*contractHAHTTPService) ResolveLinkageSuggestion(context.Context, homeassistant.Actor, string, homeassistant.SuggestionDecision) (homeassistant.LinkageSuggestion, error) { return homeassistant.LinkageSuggestion{}, nil }
func (*contractHAHTTPService) UpdateDevicePermissions(context.Context, homeassistant.Actor, []homeassistant.PermissionRequest) error {
	return nil
}
func (*contractHAHTTPService) UpdatePermission(context.Context, homeassistant.Actor, homeassistant.PermissionRequest) (homeassistant.PermissionDTO, error) { return homeassistant.PermissionDTO{}, nil }

func contractHAClaims() auth.AccessTokenClaims { return auth.AccessTokenClaims{DeviceID: "device-1", UserID: "user-1", FamilyID: "family-1", Role: string(homeassistant.RoleMember), ExpiresAt: time.Now().Add(time.Hour)} }

func TestHAErrorStatusMappingCoversStableContract(t *testing.T) {
	cases := []struct { code string; want int }{
		{string(homeassistant.CodeUnauthorized), http.StatusUnauthorized},
		{string(homeassistant.CodeForbidden), http.StatusForbidden},
		{string(homeassistant.CodeNotFound), http.StatusNotFound},
		{string(homeassistant.CodeIntegrationUnavailable), http.StatusServiceUnavailable},
		{string(homeassistant.CodeNotConfigured), http.StatusServiceUnavailable},
		{string(homeassistant.CodeAuditFailure), http.StatusInternalServerError},
		{"HA_INVALID_PARAMETERS", http.StatusBadRequest},
		{string(homeassistant.CodeUnsupportedCommand), http.StatusBadRequest},
	}
	for _, test := range cases {
		status := haStatus(test.code)
		if status != test.want { t.Errorf("haStatus(%q) = %d, want %d", test.code, status, test.want) }
	}
}

func TestHAServiceErrorsDoNotExposeUnderlyingHAOrTokenDetails(t *testing.T) {
	secret := "secret-token-123456"
	underlying := errors.New("POST /api/services/light/turn_on token=" + secret)
	code, message, details, status := mapServiceError(&homeassistant.BusinessError{Code: homeassistant.CodeIntegrationUnavailable, Message: "Home Assistant command failed", Cause: underlying})
	if code != string(homeassistant.CodeIntegrationUnavailable) || status != http.StatusServiceUnavailable { t.Fatalf("mapped error = %q/%d", code, status) }
	if strings.Contains(message, secret) || details != nil { t.Fatalf("mapped error exposed sensitive details: message=%q details=%#v", message, details) }
}

func TestHAIntegrationHTTPResponseDoesNotExposeTokenFields(t *testing.T) {
	service := &contractHAHTTPService{create: homeassistant.IntegrationDTO{ID: "integration-1", Name: "HA", BaseURL: "http://ha.local", Status: homeassistant.IntegrationHealthy, Enabled: true}}
	handler := NewRouter(Dependencies{HomeAssistant: service, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: contractHAClaims()}})
	req := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/integrations", strings.NewReader(`{"name":"HA","base_url":"http://ha.local","access_token":"secret-token-123456"}`))
	req.Header.Set("Authorization", "Bearer token")
	req.Header.Set("Content-Type", "application/json")
	resp := httptest.NewRecorder()
	handler.ServeHTTP(resp, req)
	if resp.Code != http.StatusCreated { t.Fatalf("status = %d, body=%s", resp.Code, resp.Body.String()) }
	body := resp.Body.String()
	for _, forbidden := range []string{"secret-token-123456", "access_token", "key_version", "ciphertext"} {
		if strings.Contains(body, forbidden) { t.Fatalf("HTTP response contains forbidden field %q: %s", forbidden, body) }
	}
}

func TestHAEntityCatalogRouteReturnsDiscoveryMetadata(t *testing.T) {
	service := &contractHAHTTPService{catalog: []homeassistant.EntityDTO{{ID: "row-1", IntegrationID: "integration-1", EntityID: "light.kitchen", Domain: "light", Name: "Kitchen", IsVisible: true, IsControllable: true}}}
	handler := NewRouter(Dependencies{HomeAssistant: service, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: contractHAClaims()}})
	req := httptest.NewRequest(http.MethodGet, "/api/v1/home-assistant/integrations/integration-1/catalog", nil)
	req.Header.Set("Authorization", "Bearer token")
	resp := httptest.NewRecorder()
	handler.ServeHTTP(resp, req)
	if resp.Code != http.StatusOK { t.Fatalf("status = %d, body=%s", resp.Code, resp.Body.String()) }
	var body struct { Entities []entityJSON `json:"entities"` }
	if err := json.Unmarshal(resp.Body.Bytes(), &body); err != nil { t.Fatal(err) }
	if len(body.Entities) != 1 || body.Entities[0].EntityID != "light.kitchen" { t.Fatalf("catalog = %#v", body.Entities) }
}

func (s *contractHAHTTPService) ProbeConnection(_ context.Context, actor homeassistant.Actor, input homeassistant.ConnectionProbe) (homeassistant.ConnectionTestDTO, error) {
	s.probe, s.lastActor = input, actor
	return homeassistant.ConnectionTestDTO{Connected: true, CheckedAt: time.Now().UTC()}, nil
}

func TestHAConnectionProbeHTTP(t *testing.T) {
	service := &contractHAHTTPService{}
	claims := contractHAClaims()
	claims.Role = string(homeassistant.RoleOwner)
	handler := NewRouter(Dependencies{HomeAssistant: service, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: claims}})
	const body = `{"base_url":"http://ha.local:8123","access_token":"temporary-token-for-test"}`
	send := func(payload string, authenticated bool) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/connection-test", strings.NewReader(payload))
		if authenticated {
			req.Header.Set("Authorization", "Bearer session")
		}
		req.Header.Set("Content-Type", "application/json")
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, req)
		return response
	}
	if send(body, false).Code != http.StatusUnauthorized ||
		send(`{"unexpected":true}`, true).Code != http.StatusBadRequest || service.probe.BaseURL != "" {
		t.Fatal("invalid request reached the service")
	}
	resp := send(body, true)
	if resp.Code != http.StatusOK || service.lastActor.FamilyID != claims.FamilyID ||
		service.probe.BaseURL != "http://ha.local:8123" || service.probe.AccessToken == nil ||
		*service.probe.AccessToken != "temporary-token-for-test" || service.probe.IntegrationID != nil {
		t.Fatal("draft connection request was not forwarded correctly")
	}
	var response connectionTestJSON
	if json.Unmarshal(resp.Body.Bytes(), &response) != nil || !response.Connected || response.CheckedAt.IsZero() ||
		strings.Contains(resp.Body.String(), "temporary-token") || strings.Contains(resp.Body.String(), "ha.local") {
		t.Fatal("invalid connection test response")
	}
}

func TestHACommandHTTPRejectsRawServiceDataAndPreservesTypedRequestID(t *testing.T) {
	service := &contractHAHTTPService{}
	handler := NewRouter(Dependencies{HomeAssistant: service, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: contractHAClaims()}})
	bad := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/entities/light.kitchen/commands?integration_id=integration-1", strings.NewReader(`{"command":"turn_on","request_id":"123e4567-e89b-12d3-a456-426614174000","service_data":{"brightness":100}}`))
	bad.Header.Set("Authorization", "Bearer token")
	bad.Header.Set("Content-Type", "application/json")
	badResponse := httptest.NewRecorder()
	handler.ServeHTTP(badResponse, bad)
	if badResponse.Code != http.StatusBadRequest { t.Fatalf("raw service_data status = %d, body=%s", badResponse.Code, badResponse.Body.String()) }
	if service.commandCalls != 0 { t.Fatalf("service called for rejected raw command: %d", service.commandCalls) }

	good := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/entities/light.kitchen/commands?integration_id=integration-1", strings.NewReader(`{"command":"turn_on","parameters":{},"request_id":"123e4567-e89b-12d3-a456-426614174000"}`))
	good.Header.Set("Authorization", "Bearer token")
	good.Header.Set("Content-Type", "application/json")
	goodResponse := httptest.NewRecorder()
	handler.ServeHTTP(goodResponse, good)
	if goodResponse.Code != http.StatusOK { t.Fatalf("typed command status = %d, body=%s", goodResponse.Code, goodResponse.Body.String()) }
	if service.commandCalls != 1 || service.lastCommand.RequestID != "123e4567-e89b-12d3-a456-426614174000" || service.lastCommand.Command != homeassistant.CommandTurnOn { t.Fatalf("forwarded request = %#v, calls=%d", service.lastCommand, service.commandCalls) }
}

func TestHACommandHTTPRejectsUnknownJSONEvenWhenRequestIDIsPresent(t *testing.T) {
	service := &contractHAHTTPService{}
	handler := NewRouter(Dependencies{HomeAssistant: service, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: contractHAClaims()}})
	req := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/entities/light.kitchen/commands?integration_id=integration-1", strings.NewReader(`{"command":"turn_on","parameters":{"domain":"light"},"request_id":"123e4567-e89b-12d3-a456-426614174000"}`))
	req.Header.Set("Authorization", "Bearer token")
	req.Header.Set("Content-Type", "application/json")
	resp := httptest.NewRecorder()
	handler.ServeHTTP(resp, req)
	if resp.Code != http.StatusBadRequest { t.Fatalf("unknown typed parameter status = %d, body=%s", resp.Code, resp.Body.String()) }
	var payload map[string]any
	if err := json.Unmarshal(resp.Body.Bytes(), &payload); err != nil { t.Fatalf("error response is not JSON: %v", err) }
}

func TestUserBearerCannotSubmitTrustedHomeAssistantEvent(t *testing.T) {
	handler := NewRouter(Dependencies{HomeAssistant: &contractHAHTTPService{}, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: contractHAClaims()}})
	req := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/events", strings.NewReader(`{"integration_id":"integration-1","entity_id":"switch.washer","appliance_run_id":"invented-run","state":"completed"}`))
	req.Header.Set("Authorization", "Bearer token")
	req.Header.Set("Content-Type", "application/json")
	resp := httptest.NewRecorder()
	handler.ServeHTTP(resp, req)
	if resp.Code != http.StatusForbidden || !strings.Contains(resp.Body.String(), "HA_EVENT_SOURCE_UNTRUSTED") {
		t.Fatalf("untrusted event accepted: %d %s", resp.Code, resp.Body.String())
	}
}

type revokedClaimsAuthorizer struct{}

func (revokedClaimsAuthorizer) AuthorizeClaims(context.Context, auth.AccessTokenClaims) (auth.AccessTokenClaims, error) {
	return auth.AccessTokenClaims{}, errors.New("revoked device")
}
func TestUnexpiredBearerStillRequiresCurrentAuthorization(t *testing.T) {
	handler := NewRouter(Dependencies{HomeAssistant: &contractHAHTTPService{}, Verifier: contractHAVerifier{claims: contractHAClaims()}, Authorizer: revokedClaimsAuthorizer{}})
	req := httptest.NewRequest(http.MethodGet, "/api/v1/home-assistant/entities", nil)
	req.Header.Set("Authorization", "Bearer token")
	resp := httptest.NewRecorder()
	handler.ServeHTTP(resp, req)
	if resp.Code != http.StatusUnauthorized {
		t.Fatalf("revoked token accepted: %d %s", resp.Code, resp.Body.String())
	}
}

func TestHACommandPreservesAuthenticatedDeviceIdentity(t *testing.T){
 service:=&contractHAHTTPService{}
 claims:=contractHAClaims();claims.DeviceID="device-1"
 handler:=NewRouter(Dependencies{HomeAssistant:service,Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims:claims}})
 req:=httptest.NewRequest(http.MethodPost,"/api/v1/home-assistant/entities/light.kitchen/commands?integration_id=integration-1",strings.NewReader(`{"command":"turn_on","parameters":{},"request_id":"123e4567-e89b-12d3-a456-426614174000"}`))
 req.Header.Set("Authorization","Bearer token");req.Header.Set("Content-Type","application/json")
 resp:=httptest.NewRecorder();handler.ServeHTTP(resp,req)
 if resp.Code!=http.StatusOK||service.lastActor.DeviceID!="device-1"{t.Fatalf("HTTP command lost device identity: %#v %d",service.lastActor,resp.Code)}
}

func TestReviewGrantsRouteRejectsClientCommandsAndIdentity(t *testing.T) {
	service := &contractHAHTTPService{}
	claims := contractHAClaims()
	claims.Role = string(homeassistant.RoleOwner)
	handler := NewRouter(Dependencies{HomeAssistant: service, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: claims}})
	for _, tc := range []struct {
		body string
		auth bool
		code int
	}{
		{`{"operation":"preview","user_id":"10000000-0000-4000-8000-000000000002","integration_id":"30000000-0000-4000-8000-000000000001"}`, false, 401},
		{`{"operation":"preview","family_id":"other"}`, true, 400},
		{`{"operation":"preview","role":"member"}`, true, 400},
		{`{"operation":"apply","allowed_commands":["turn_on"]}`, true, 400},
		{`{"operation":"preview","user_id":"10000000-0000-4000-8000-000000000002","integration_id":"30000000-0000-4000-8000-000000000001"}`, true, 200},
	} {
		request := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/permission-grants", strings.NewReader(tc.body))
		request.Header.Set("Content-Type", "application/json")
		if tc.auth {
			request.Header.Set("Authorization", "Bearer token")
		}
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		if response.Code != tc.code {
			t.Fatalf("grant status = %d, want %d", response.Code, tc.code)
		}
	}
	if service.lastActor.Role != homeassistant.RoleOwner || service.lastActor.FamilyID != claims.FamilyID {
		t.Fatal("review lost the authenticated actor")
	}
}

func TestDeviceLayoutRouteRequiresAuthenticationAndRejectsPermissionFields(t *testing.T) {
	service := &contractHAHTTPService{}
	handler := NewRouter(Dependencies{HomeAssistant: service, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: contractHAClaims()}})
	for _, tc := range []struct {
		body string
		auth bool
		code int
	}{
		{`{"action":"hide","members":[{"id":"row","revision":""}]}`, false, 401},
		{`{"action":"hide","members":[{"id":"row","revision":""}],"can_control":true}`, true, 400},
		{`{"action":"hide","members":[{"id":"row","revision":""}]}`, true, 204},
	} {
		req := httptest.NewRequest(http.MethodPut, "/api/v1/home-assistant/integrations/integration-1/layout", strings.NewReader(tc.body))
		req.Header.Set("Content-Type", "application/json")
		if tc.auth {
			req.Header.Set("Authorization", "Bearer token")
		}
		resp := httptest.NewRecorder()
		handler.ServeHTTP(resp, req)
		if resp.Code != tc.code {
			t.Fatalf("layout status = %d, want %d: %s", resp.Code, tc.code, resp.Body.String())
		}
	}
}
func TestHADiscoveryQueryBoundaries(t *testing.T) {
	handler := NewRouter(Dependencies{
		HomeAssistant: &contractHAHTTPService{},
		Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: contractHAClaims()},
	})
	for _, tc := range []struct {
		query string
		want  int
	}{
		{"", 200}, {"preview=true", 200}, {"revision=snapshot", 200},
		{"preview=false", 400}, {"preview=TRUE", 400}, {"preview=", 400},
		{"preview=true&revision=snapshot", 400}, {"preview=true&preview=true", 400},
		{"revision", 400}, {"revision=", 400}, {"revision=%20", 400},
		{"revision=a&revision=b", 400}, {"revision=%zz", 400}, {"revison=abc", 400},
	} {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/integrations/ha/discover", nil)
		req.URL.RawQuery = tc.query
		req.Header.Set("Authorization", "Bearer token")
		resp := httptest.NewRecorder()
		handler.ServeHTTP(resp, req)
		if resp.Code != tc.want {
			t.Errorf("query %q: status %d, want %d, body %s", tc.query, resp.Code, tc.want, resp.Body)
		}
	}
}

func (*contractHAHTTPService) Fusion(context.Context, homeassistant.Actor, string) (homeassistant.FusionView, error) {
	return homeassistant.FusionView{}, nil
}
func (*contractHAHTTPService) SetFloorAccess(context.Context, homeassistant.Actor, string, homeassistant.FloorGrant) error {
	return nil
}

func TestFusionRoutes(t *testing.T) {
	handler := NewRouter(Dependencies{HomeAssistant: &contractHAHTTPService{}, Authorizer: allowTestClaims{}, Verifier: contractHAVerifier{claims: contractHAClaims()}})
	for _, tc := range []struct {
		method, path, body string
		auth               bool
		code               int
	}{
		{"GET", "fusion", "", false, 401},
		{"GET", "fusion", "", true, 200},
		{"PUT", "floor-access", `{"user_id":"user","view":true}`, false, 401},
		{"PUT", "floor-access", `{"user_id":"user","view":true,"role":"owner"}`, true, 400},
		{"PUT", "floor-access", `{"user_id":"user","view":false}`, true, 204},
	} {
		req := httptest.NewRequest(tc.method, "/api/v1/home-assistant/integrations/integration-1/"+tc.path, strings.NewReader(tc.body))
		req.Header.Set("Content-Type", "application/json")
		if tc.auth {
			req.Header.Set("Authorization", "Bearer token")
		}
		resp := httptest.NewRecorder()
		handler.ServeHTTP(resp, req)
		if resp.Code != tc.code {
			t.Fatalf("%s: got %d, want %d", tc.path, resp.Code, tc.code)
		}
		if tc.code == 200 && !strings.Contains(resp.Header().Get("Cache-Control"), "no-store") {
			t.Fatal("cacheable floor")
		}
	}
}
