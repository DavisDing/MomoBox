package auth_test

import (
	"context"
	"testing"
	"time"

	"github.com/momobox/backend/internal/auth"
)

type invitedMemberships struct {
	membershipRepo
	users   *userRepo
	refresh *refreshRepo
	hash    string
}

func (r *invitedMemberships) CreateInvited(ctx context.Context, user auth.StoredUser, hash string, session auth.RefreshTokenRecord) error {
	r.hash = hash
	if err := r.users.Create(ctx, user); err != nil {
		return err
	}
	return r.refresh.Create(ctx, session)
}

func TestInvitedRegistrationWaitsForApprovalAndRefresh(t *testing.T) {
	users := &userRepo{users: map[string]auth.StoredUser{}}
	refresh := &refreshRepo{records: map[string]auth.RefreshTokenRecord{}}
	memberships := &invitedMemberships{users: users, refresh: refresh}
	issuer := &recordingIssuer{}
	service, err := auth.NewService(users, refresh, memberships, &deviceRepo{}, testHasher{}, issuer,
		&testRandom{}, &testIDs{}, testClock{now: time.Now()}, auth.ServiceConfig{
			RegistrationMode: auth.RegistrationInviteOnly, RefreshPepper: []byte("pepper"),
		})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	request := auth.RegisterRequest{
		Email: "applicant@example.test", Nickname: "Applicant",
		Password: "correct horse battery", InviteCode: "fixture-invite-code",
	}
	response, err := service.Register(ctx, request)
	if err != nil {
		t.Fatal(err)
	}
	if memberships.hash == "" || memberships.hash == request.InviteCode || len(issuer.issued) != 1 {
		t.Fatal("registration must use the invitation repository and issue one session")
	}
	claims := issuer.issued[0]
	if claims.UserID != response.User.ID || claims.FamilyID != "" || claims.Role != "" || claims.DeviceID != "" {
		t.Fatal("pending request granted access")
	}
	memberships.current = auth.FamilyMembership{FamilyID: "home", Role: "member"}
	memberships.hasCurrent = true
	if _, err := service.Refresh(ctx, auth.RefreshRequest{RefreshToken: response.RefreshToken}); err != nil {
		t.Fatal(err)
	}
	if len(issuer.issued) != 2 || issuer.issued[1].FamilyID != "home" || issuer.issued[1].Role != "member" || issuer.issued[1].DeviceID != "" {
		t.Fatal("approval must take effect on refresh without attaching a device")
	}
}
