package httpapi_test

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/family"
	"github.com/momobox/backend/internal/httpapi"
)

func familyRouter(service *familyFake, claims auth.AccessTokenClaims) http.Handler {
	return httpapi.NewRouter(httpapi.Dependencies{
		Family: service, Authorizer: allowTestClaims{}, Verifier: verifier{claims: claims},
	})
}

func familyCall(handler http.Handler, method, path, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, "/api/v1/families/"+path, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer signed-token")
	req.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	handler.ServeHTTP(w, req)
	return w
}

func TestApplicantRoutesDoNotRequireOrIssueFamilyScope(t *testing.T) {
	claims := validClaims()
	claims.FamilyID, claims.Role, claims.DeviceID = "", "", ""
	service := &familyFake{}
	handler := familyRouter(service, claims)
	w := familyCall(handler, "GET", "join-requests/me?user_id=other", "")
	if w.Code != 200 || strings.TrimSpace(w.Body.String()) != `{"request":null}` || service.userID != claims.UserID {
		t.Fatalf("empty status: %d %s", w.Code, w.Body)
	}
	w = familyCall(handler, "POST", "join", `{"code":"invite-code"}`)
	var result family.JoinRequestResponse
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Request == nil ||
		result.Request.Applicant.ID != claims.UserID || result.Request.Status != family.JoinPending ||
		strings.Contains(w.Body.String(), "membership") || strings.Contains(w.Body.String(), "invite-code") {
		t.Fatalf("application: %d %s", w.Code, w.Body)
	}
	w = familyCall(handler, "POST", "join", `{"code":"expired-code"}`)
	if w.Code != 404 || !strings.Contains(w.Body.String(), "FAMILY_INVITE_EXPIRED") {
		t.Fatalf("expired code: %d %s", w.Code, w.Body)
	}
	if w = familyCall(handler, "GET", "join-requests", ""); w.Code != 403 {
		t.Fatalf("applicant read review queue: %d", w.Code)
	}
}

func TestFamilyManagementRoutesUseVerifiedActorAndFamily(t *testing.T) {
	for _, tc := range []struct {
		role, method, path, body string
		status                   int
	}{
		{"member", "GET", "join-requests", "", 403},
		{"member", "POST", "join-requests/review", `{"request_id":"a","decision":"approve"}`, 403},
		{"member", "POST", "members/remove", `{"user_id":"other"}`, 403},
		{"admin", "POST", "members/role", `{"user_id":"other","role":"admin"}`, 403},
		{"admin", "GET", "join-requests", "", 200},
		{"admin", "POST", "join-requests/review", `{"request_id":"other","decision":"approve"}`, 200},
		{"admin", "POST", "members/remove", `{"user_id":"other"}`, 204},
		{"owner", "POST", "members/role", `{"user_id":"other","role":"admin"}`, 204},
		{"owner", "POST", "members/remove", `{"user_id":"other","family_id":"stranger"}`, 400},
		{"owner", "POST", "join-requests/review", `{"decision":"approve","actor_id":"other"}`, 400},
		{"owner", "GET", "members/remove", "", 405},
	} {
		claims := validClaims()
		claims.Role = tc.role
		service := &familyFake{}
		w := familyCall(familyRouter(service, claims), tc.method, tc.path, tc.body)
		if w.Code != tc.status {
			t.Fatalf("%s %s %s: got %d want %d", tc.role, tc.method, tc.path, w.Code, tc.status)
		}
		if tc.status >= 400 {
			if service.userID != "" {
				t.Fatal("denied request reached service")
			}
			continue
		}
		if service.familyID != claims.FamilyID || service.userID != claims.UserID {
			t.Fatal("wrong family or user")
		}
		if tc.method == "POST" && service.target != "other" {
			t.Fatal("wrong target")
		}
		if tc.status == 204 && w.Body.Len() != 0 {
			t.Fatal("unexpected response body")
		}
		if tc.path == "members/role" && service.role != family.RoleAdmin {
			t.Fatal("role not transferred")
		}
		if tc.path == "join-requests/review" && (service.decision != "approve" || !strings.Contains(w.Body.String(), `"reviewed_by":"user-1"`)) {
			t.Fatal("review not transferred")
		}
		if tc.path == "join-requests" && strings.TrimSpace(w.Body.String()) != `{"requests":[]}` {
			t.Fatal("empty queue must be an array")
		}
	}
}

func TestMemberWritesShareRateBudget(t *testing.T) {
	handler := familyRouter(&familyFake{}, validClaims())
	for n := 0; n < 30; n++ {
		w := familyCall(handler, "POST", "members/role", `{"user_id":"other","role":"member"}`)
		if w.Code != 204 {
			t.Fatalf("role change %d: %d", n, w.Code)
		}
	}
	w := familyCall(handler, "POST", "members/remove", `{"user_id":"other"}`)
	if w.Code != 429 || w.Header().Get("Retry-After") == "" {
		t.Fatalf("no shared rate limit: %d", w.Code)
	}
	if w = familyCall(handler, "GET", "members", ""); w.Code != 200 {
		t.Fatal("read blocked after throttling")
	}
}
