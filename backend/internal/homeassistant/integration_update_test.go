package homeassistant

import (
	"context"
	"testing"
)

func TestAddressChangeRequiresExplicitTokenAtSave(t *testing.T) {
	ctx := context.Background()
	saved := contractIntegration("home", "ha")
	service, repo, _, _, _, cipher, _ := contractService(saved, HAEntity{})
	admin := Actor{UserID: "admin", FamilyID: "home", Role: RoleAdmin}
	address, invalid, token := "https://new.local", "short", "temporary-replacement-token"
	for _, input := range []*string{nil, &invalid} {
		_, err := service.UpdateIntegration(ctx, admin, saved.ID, UpdateIntegrationRequest{BaseURL: &address, AccessToken: input})
		if businessCode(t, err) != CodeInvalidToken || len(repo.updates) != 0 || repo.items[saved.ID].BaseURL != saved.BaseURL {
			t.Fatal("invalid update replaced the saved connection")
		}
	}
	same := saved.BaseURL + "/"
	if _, err := service.UpdateIntegration(ctx, admin, saved.ID, UpdateIntegrationRequest{BaseURL: &same}); err != nil {
		t.Fatal(err)
	}
	if _, err := service.UpdateIntegration(ctx, admin, saved.ID, UpdateIntegrationRequest{BaseURL: &address, AccessToken: &token}); err != nil {
		t.Fatal(err)
	}
	if cipher.encryptInput != token || repo.items[saved.ID].BaseURL != address {
		t.Fatal("new address and submitted token were not saved together")
	}
}

func TestMemberCannotReadLinkageConfiguration(t *testing.T) {
	service := &Service{}
	_, err := service.ListLinkageRules(context.Background(), Actor{UserID: "member", FamilyID: "home", Role: RoleMember})
	if businessCode(t, err) != CodeForbidden {
		t.Fatal("linkage configuration must require a manager")
	}
}
