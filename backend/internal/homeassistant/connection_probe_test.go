package homeassistant

import (
	"context"
	"errors"
	"strings"
	"testing"
)

type probeClient struct {
	Client
	address, token string
	calls          int
	result         ConnectionResult
	err            error
}

func (c *probeClient) Test(_ context.Context, address, token string) (ConnectionResult, error) {
	c.calls++
	c.address, c.token = address, token
	return c.result, c.err
}

func TestDraftProbeWithoutStorage(t *testing.T) {
	token := "temporary-token-for-test"
	client := &probeClient{result: ConnectionResult{Connected: true, ServerVersion: token}}
	// No repository, token cipher, discovery or command client is available.
	service := &Service{Client: client}
	owner := Actor{UserID: "owner", FamilyID: "home", Role: RoleOwner}
	req := ConnectionProbe{BaseURL: "http://ha.local:8123/", AccessToken: &token}
	result, err := service.ProbeConnection(context.Background(), owner, req)
	if err != nil || !result.Connected || result.CheckedAt.IsZero() || result.ServerVersion != "" ||
		client.address != "http://ha.local:8123" || client.token != token || client.calls != 1 {
		t.Fatal("expected one successful draft probe without persistence")
	}
	client.result = ConnectionResult{ErrorCode: "invalid_credentials"}
	result, err = service.ProbeConnection(context.Background(), owner, req)
	if err != nil || result.Connected || result.ErrorCode != "invalid_credentials" {
		t.Fatal("expected a rejected token, not a NAS authentication failure")
	}
	client.err = errors.New("upstream error with " + token)
	_, err = service.ProbeConnection(context.Background(), owner, req)
	if businessCode(t, err) != CodeIntegrationUnavailable || strings.Contains(err.Error(), token) {
		t.Fatal("expected a sanitized connection error")
	}
}

func TestProbePreservesSavedConnectionAndChecksTarget(t *testing.T) {
	saved := contractIntegration("home", "ha")
	service, repo, _, _, _, cipher, _ := contractService(saved, HAEntity{})
	client := &probeClient{result: ConnectionResult{Connected: true}}
	service.Client = client
	admin := Actor{UserID: "admin", FamilyID: "home", Role: RoleAdmin}
	token, invalid := "replacement-token-test", "short"
	draft := ConnectionProbe{BaseURL: "https://new.local", AccessToken: &token}
	existing := ConnectionProbe{BaseURL: saved.BaseURL, IntegrationID: &saved.ID}
	for _, tc := range []struct {
		actor Actor
		input ConnectionProbe
		code  ErrorCode
	}{
		{Actor{}, draft, CodeUnauthorized},
		{Actor{UserID: "member", FamilyID: "home", Role: RoleMember}, draft, CodeForbidden},
		{Actor{UserID: "owner", FamilyID: "other", Role: RoleOwner}, existing, CodeNotFound},
		{admin, ConnectionProbe{BaseURL: saved.BaseURL}, CodeInvalidArgument},
		{admin, ConnectionProbe{BaseURL: saved.BaseURL, IntegrationID: &saved.ID, AccessToken: &token}, CodeInvalidArgument},
		{admin, ConnectionProbe{BaseURL: draft.BaseURL, IntegrationID: &saved.ID}, CodeInvalidURL},
		{admin, ConnectionProbe{BaseURL: "http://ha.local/path", AccessToken: &token}, CodeInvalidURL},
		{admin, ConnectionProbe{BaseURL: saved.BaseURL, AccessToken: &invalid}, CodeInvalidToken},
	} {
		_, err := service.ProbeConnection(context.Background(), tc.actor, tc.input)
		if businessCode(t, err) != tc.code || client.calls != 0 {
			t.Fatalf("expected %s and no HA call", tc.code)
		}
	}
	if _, err := service.ProbeConnection(context.Background(), admin, existing); err != nil ||
		client.address != saved.BaseURL || client.token != cipher.plaintext {
		t.Fatal("expected the saved connection at its original address")
	}
	client.result = ConnectionResult{ErrorCode: "invalid_credentials"}
	if result, err := service.ProbeConnection(context.Background(), admin, draft); err != nil ||
		result.Connected || client.address != draft.BaseURL || client.token != token || client.calls != 2 {
		t.Fatal("draft did not exclusively use the new credentials")
	}
	if len(repo.updates) != 0 || len(repo.items) != 1 || repo.items[saved.ID].LastCheckedAt != nil {
		t.Fatal("probe changed the saved integration")
	}
}
