package httpapi

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/momobox/backend/internal/auth"
)

func TestAuthorizationRequiredForSetupAndFamilySessions(t *testing.T) {
	for _, family := range []string{"", "family"} {
		h := NewRouter(Dependencies{Auth: fakeAuthService{}, Verifier: testVerifier{claims: auth.AccessTokenClaims{
			UserID: "user", FamilyID: family, ExpiresAt: time.Now().Add(time.Hour),
		}}})
		r := httptest.NewRequest(http.MethodGet, "/api/v1/me", nil)
		r.Header.Set("Authorization", "Bearer test")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != http.StatusInternalServerError || !strings.Contains(w.Body.String(), "HTTPAPI_CONFIGURATION_ERROR") {
			t.Fatalf("missing authorizer did not fail closed: %d", w.Code)
		}
	}
}

func TestUnboundSessionCannotUseHomeAssistant(t *testing.T) {
	claims := contractHAClaims()
	claims.DeviceID = ""
	h := NewRouter(Dependencies{HomeAssistant: &contractHAHTTPService{}, Authorizer: allowTestClaims{}, Verifier: testVerifier{claims: claims}})
	for _, endpoint := range []struct{ method, path string }{
		{"GET", "integrations"}, {"POST", "connection-test"}, {"GET", "entities"},
		{"POST", "entities/light.lamp/commands"}, {"POST", "permission-grants"},
	} {
		r := httptest.NewRequest(endpoint.method, "/api/v1/home-assistant/"+endpoint.path, nil)
		r.Header.Set("Authorization", "Bearer test")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != http.StatusForbidden {
			t.Fatalf("%s returned %d without device", endpoint.path, w.Code)
		}
	}
}

func TestLoginRateWindowAndRecovery(t *testing.T) {
	now := time.Unix(1000, 0)
	h := NewRouter(Dependencies{Auth: fakeAuthService{}, Config: Config{Now: func() time.Time { return now }}})
	send := func(email string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(http.MethodPost, "/api/v1/auth/login", strings.NewReader(
			`{"email":"`+email+`","password":"test-input"}`))
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
	for i := 0; i < 10; i++ {
		if w := send("user@example.test"); w.Code != 200 {
			t.Fatalf("login within budget: %d", w.Code)
		}
	}
	w := send(" USER@example.test ")
	if w.Code != 429 || w.Header().Get("Retry-After") != "60" || !strings.Contains(w.Body.String(), "RATE_LIMITED") {
		t.Fatalf("unexpected limit response: %d %s", w.Code, w.Body.String())
	}
	if send("other@example.test").Code != 200 {
		t.Fatal("unrelated account consumed the same budget")
	}
	now = now.Add(time.Minute)
	if send("user@example.test").Code != 200 {
		t.Fatal("login did not recover after cooldown")
	}
}

func TestRefreshLimitTracksAccountAndDevice(t *testing.T) {
	limit := NewRefreshLimit()
	now := time.Unix(1000, 0)
	for _, device := range []string{"first", "second", "third"} {
		for i := 0; i < 30; i++ {
			if wait := limit("user", device, now); wait != 0 {
				t.Fatalf("early cooldown %d", wait)
			}
		}
	}
	if limit("user", "fourth", now) == 0 || limit("other", "fourth", now) != 0 {
		t.Fatal("refresh budget must follow the account")
	}
	if limit("user", "first", now.Add(time.Minute)) != 0 {
		t.Fatal("refresh budget did not recover")
	}
}

func TestConnectionTestLimitSharedAcrossIntegrationsAndDrafts(t *testing.T) {
	claims := contractHAClaims()
	claims.Role = "owner"
	now := time.Now()
	h := NewRouter(Dependencies{
		HomeAssistant: &contractHAHTTPService{},
		Authorizer:    allowTestClaims{},
		Verifier:      testVerifier{claims: claims},
		Config:        Config{Now: func() time.Time { return now }},
	})
	send := func(path string) int {
		r := httptest.NewRequest(http.MethodPost, "/api/v1/home-assistant/"+path, nil)
		r.Header.Set("Authorization", "Bearer test")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Code
	}
	for i := 0; i < 20; i++ {
		if got := send("integrations/first/test"); got != http.StatusOK {
			t.Fatalf("connection test inside budget: %d", got)
		}
	}
	for _, path := range []string{"integrations/second/test", "connection-test"} {
		if got := send(path); got != http.StatusTooManyRequests {
			t.Fatalf("%s did not share the connection test budget: %d", path, got)
		}
	}
}

func TestLogoutAllRequiresExplicitConfirmationAndNoTarget(t *testing.T) {
	claims := contractHAClaims()
	h := NewRouter(Dependencies{Auth: fakeAuthService{}, Authorizer: allowTestClaims{}, Verifier: testVerifier{claims: claims}})
	for body, want := range map[string]int{`{}`: 400, `{"confirm":true,"user_id":"other"}`: 400, `{"confirm":true}`: 204} {
		r := httptest.NewRequest("POST", "/api/v1/auth/logout-all", strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer test")
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("logout-all response %d want %d", w.Code, want)
		}
	}
}
