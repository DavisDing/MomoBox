package httpapi

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/momobox/backend/internal/auth"
	syncdomain "github.com/momobox/backend/internal/sync"
)

type allowTestClaims struct{}

func (allowTestClaims) AuthorizeClaims(_ context.Context, c auth.AccessTokenClaims) (auth.AccessTokenClaims, error) {
	return c, nil
}

type testVerifier struct {
	claims auth.AccessTokenClaims
	err    error
}

func (v testVerifier) Verify(string, time.Time) (auth.AccessTokenClaims, error) {
	return v.claims, v.err
}

func TestRouterRejectsMissingServiceWithoutClaimingSuccess(t *testing.T) {
	handler := NewRouter(Dependencies{Authorizer: allowTestClaims{}, Verifier: testVerifier{claims: auth.AccessTokenClaims{
		UserID: "user-1", ExpiresAt: time.Now().Add(time.Hour),
	}}})
	req := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", strings.NewReader(`{"email":"a@example.com","password":"long-enough-password"}`))
	req.Header.Set("Content-Type", "application/json")
	resp := httptest.NewRecorder()
	handler.ServeHTTP(resp, req)
	if resp.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want %d; body=%s", resp.Code, http.StatusInternalServerError, resp.Body.String())
	}
	if !strings.Contains(resp.Body.String(), "HTTPAPI_CONFIGURATION_ERROR") {
		t.Fatalf("body does not identify configuration error: %s", resp.Body.String())
	}
}

func TestProtectedRouteRequiresBearerToken(t *testing.T) {
	handler := NewRouter(Dependencies{Auth: fakeAuthService{}})
	req := httptest.NewRequest(http.MethodGet, "/api/v1/me", nil)
	resp := httptest.NewRecorder()
	handler.ServeHTTP(resp, req)
	if resp.Code != http.StatusUnauthorized {
		t.Fatalf("status = %d, want %d; body=%s", resp.Code, http.StatusUnauthorized, resp.Body.String())
	}
}

type conflictResolveService struct {
	SyncService
	request syncdomain.ConflictResolveRequest
}

func (s *conflictResolveService) ResolveConflict(_ context.Context, request syncdomain.ConflictResolveRequest) (syncdomain.ConflictResolveResponse, error) {
	s.request = request
	return syncdomain.ConflictResolveResponse{Accepted: true}, nil
}

func TestResolveConflictAcceptsAppJSON(t *testing.T) {
	service := &conflictResolveService{}
	handler := NewRouter(Dependencies{Sync: service, Authorizer: allowTestClaims{}, Verifier: testVerifier{claims: auth.AccessTokenClaims{
		UserID: "user-1", DeviceID: "device-1", ExpiresAt: time.Now().Add(time.Hour),
	}}})
	req := httptest.NewRequest(http.MethodPost, "/api/v1/sync/conflicts/conflict-1/resolve", strings.NewReader(`{
		"device_id":"device-1","action":"manual_merge","expected_version":3,
		"merged_payload":{"name":"updated"},"idempotency_key":"test-resolution-key"
	}`))
	req.Header.Set("Authorization", "Bearer test-token")
	req.Header.Set("Content-Type", "application/json")
	resp := httptest.NewRecorder()
	handler.ServeHTTP(resp, req)
	got := service.request
	if resp.Code != http.StatusOK || got.DeviceID != "device-1" || got.ConflictID != "conflict-1" ||
		got.Action != syncdomain.ConflictActionManualMerge || got.ExpectedVersion != 3 ||
		got.IdempotencyKey != "test-resolution-key" || got.MergedPayload["name"] != "updated" {
		t.Fatalf("unexpected conflict resolution: HTTP %d, request=%#v, body=%s", resp.Code, got, resp.Body.String())
	}
}

type fakeAuthService struct{}

func (fakeAuthService) Register(context.Context, auth.RegisterRequest) (auth.AuthResponse, error) {
	return auth.AuthResponse{}, nil
}
func (fakeAuthService) Login(context.Context, auth.LoginRequest) (auth.AuthResponse, error) {
	return auth.AuthResponse{}, nil
}
func (fakeAuthService) Refresh(context.Context, auth.RefreshRequest) (auth.AuthResponse, error) {
	return auth.AuthResponse{}, nil
}
func (fakeAuthService) LogoutAll(context.Context, auth.AccessTokenClaims) error { return nil }
func (fakeAuthService) Logout(context.Context, auth.AccessTokenClaims, auth.RefreshRequest) error { return nil }
func (fakeAuthService) CurrentUser(context.Context, string) (auth.MeResponse, error) {
	return auth.MeResponse{}, nil
}
