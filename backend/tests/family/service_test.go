package family_test

import (
	"context"
	"errors"
	"testing"
	"time"

	family "github.com/momobox/backend/internal/family"
)

type clock struct{ now time.Time }

func (c clock) Now() time.Time { return c.now }

type ids struct{ n int }

func (g *ids) NewID() (string, error) { g.n++; return "id-" + string(rune('0'+g.n)), nil }

type codes struct{}

func (codes) NewCode() (string, error) { return "invite-code-123456789", nil }

type families struct {
	values  map[string]family.Family
	current map[string]string
	owners  map[string]family.Membership
}

func (r *families) CreateWithOwner(_ context.Context, f family.Family, owner family.Membership) error {
	r.values[f.ID] = f
	r.owners[f.ID] = owner
	r.current[owner.UserID] = f.ID
	return nil
}
func (r *families) FindCurrentForUser(_ context.Context, user string) (family.Family, family.Membership, error) {
	id, ok := r.current[user]
	if !ok {
		return family.Family{}, family.Membership{}, &family.ServiceError{Code: family.CodeNotFound, Message: "current family was not found"}
	}
	f := r.values[id]
	return f, r.owners[id], nil
}

type members struct {
	values map[string]family.Membership
	listed string
}

func key(f, u string) string { return f + ":" + u }
func (r *members) Find(_ context.Context, f, u string) (family.Membership, error) {
	m, ok := r.values[key(f, u)]
	if !ok {
		return family.Membership{}, errors.New("not found")
	}
	return m, nil
}
func (r *members) List(_ context.Context, f string) ([]family.FamilyMember, error) {
	r.listed = f
	return []family.FamilyMember{{UserSummary: family.UserSummary{ID: "owner"}, Role: family.RoleOwner}}, nil
}

func (r *members) SetMemberRole(_ context.Context, f, actor, target string, role family.Role) error {
	m := r.values[key(f, target)]
	m.Role = role
	r.values[key(f, target)] = m
	return nil
}
func (r *members) RemoveMember(_ context.Context, f, actor, target string) error {
	delete(r.values, key(f, target))
	return nil
}

type invites struct{ values map[string]family.Invite }

func (r *invites) Create(_ context.Context, i family.Invite) error {
	r.values[i.CodeHash] = i
	return nil
}

type joiner struct {
	repo    *invites
	fam     *families
	members *members
	request family.JoinRequest
}

func (r *joiner) JoinWithInvite(_ context.Context, hash, user string, now time.Time) (family.JoinRequest, error) {
	i, ok := r.repo.values[hash]
	if !ok {
		return family.JoinRequest{}, &family.ServiceError{Code: family.CodeInviteInvalid}
	}
	if r.request.Status == family.JoinPending && r.request.Applicant.ID == user && r.request.FamilyID == i.FamilyID {
		return r.request, nil
	}
	if !i.ExpiresAt.After(now) {
		return family.JoinRequest{}, &family.ServiceError{Code: family.CodeInviteExpired}
	}
	if i.RemainingUses() <= 0 {
		return family.JoinRequest{}, &family.ServiceError{Code: family.CodeInviteExhausted}
	}
	if _, exists := r.members.values[key(i.FamilyID, user)]; exists {
		return family.JoinRequest{}, &family.ServiceError{Code: family.CodeAlreadyMember}
	}
	i.UsedCount++
	r.repo.values[hash] = i
	r.request = family.JoinRequest{ID: "11111111-1111-4111-8111-111111111111", FamilyID: i.FamilyID,
		Applicant: family.UserSummary{ID: user}, Status: family.JoinPending, CreatedAt: now}
	return r.request, nil
}

func (r *joiner) LatestJoinRequest(_ context.Context, user string) (family.JoinRequest, error) {
	if r.request.Applicant.ID != user {
		return family.JoinRequest{}, nil
	}
	return r.request, nil
}

func (r *joiner) ListJoinRequests(_ context.Context, f, actor string) ([]family.JoinRequest, error) {
	if r.request.Status == family.JoinPending && r.request.FamilyID == f {
		return []family.JoinRequest{r.request}, nil
	}
	return nil, nil
}

func (r *joiner) ReviewJoinRequest(_ context.Context, f, actor, id string, approve bool, now time.Time) (family.JoinRequest, error) {
	if r.request.ID != id || r.request.FamilyID != f || r.request.Status != family.JoinPending {
		return family.JoinRequest{}, &family.ServiceError{Code: family.CodeConflict}
	}
	r.request.ReviewedBy, r.request.ReviewedAt = actor, &now
	r.request.Status = family.JoinRejected
	if approve {
		r.request.Status = family.JoinApproved
		user := r.request.Applicant.ID
		r.members.values[key(f, user)] = family.Membership{FamilyID: f, UserID: user, Role: family.RoleMember, JoinedAt: now}
		r.fam.current[user] = f
	}
	return r.request, nil
}

func newFamilyService(t *testing.T) (*family.Service, *families, *members, *invites) {
	t.Helper()
	f := &families{values: map[string]family.Family{}, current: map[string]string{}, owners: map[string]family.Membership{}}
	m := &members{values: map[string]family.Membership{}}
	i := &invites{values: map[string]family.Invite{}}
	service, err := family.NewService(f, m, i, &joiner{repo: i, fam: f, members: m}, &ids{}, codes{}, clock{now: time.Date(2026, 9, 20, 10, 30, 0, 0, time.UTC)}, []byte("pepper"))
	if err != nil {
		t.Fatal(err)
	}
	return service, f, m, i
}

func TestCreateCurrentInviteAndJoin(t *testing.T) {
	service, f, members, invites := newFamilyService(t)
	created, err := service.CreateFamily(context.Background(), "owner", family.CreateFamilyRequest{Name: "  Momo Home  "})
	if err != nil {
		t.Fatal(err)
	}
	if created.Family.Name != "Momo Home" || created.Membership.Role != family.RoleOwner {
		t.Fatalf("unexpected create response: %+v", created)
	}
	current, err := service.CurrentFamily(context.Background(), "owner")
	if err != nil || current.Family.ID != created.Family.ID {
		t.Fatalf("current family = %+v, err=%v", current, err)
	}
	members.values[key(created.Family.ID, "owner")] = created.Membership
	invite, err := service.CreateInvite(context.Background(), "owner", created.Family.ID, family.CreateInviteRequest{ExpiresInHours: 24, MaxUses: 1})
	if err != nil {
		t.Fatal(err)
	}
	if invite.Code == "" || invite.RemainingUses != 1 || len(invites.values) != 1 {
		t.Fatalf("unexpected invite: %+v", invite)
	}
	joined, err := service.Join(context.Background(), "member", family.JoinFamilyRequest{Code: invite.Code})
	if err != nil {
		t.Fatal(err)
	}
	if joined.Request == nil || joined.Request.Status != family.JoinPending || f.current["member"] != "" || len(members.values) != 1 {
		t.Fatalf("application granted access before review: %+v", joined)
	}
	ctx := context.Background()
	retry, err := service.Join(ctx, "member", family.JoinFamilyRequest{Code: "  " + invite.Code + "  "})
	if err != nil || retry.Request == nil || retry.Request.ID != joined.Request.ID {
		t.Fatalf("duplicate application with last invite use: %+v %v", retry, err)
	}
	for _, i := range invites.values {
		if i.UsedCount != 1 {
			t.Fatalf("unexpected usage: %d", i.UsedCount)
		}
	}
	if result, err := service.LatestJoinRequest(ctx, "other"); err != nil || result.Request != nil {
		t.Fatalf("another applicant saw a request: %+v %v", result, err)
	}
	pending, err := service.ListJoinRequests(ctx, "owner", created.Family.ID)
	if err != nil || len(pending.Requests) != 1 || pending.Requests[0].Applicant.ID != "member" {
		t.Fatalf("missing application: %+v %v", pending, err)
	}
	members.values[key(created.Family.ID, "admin")] = family.Membership{UserID: "admin", Role: family.RoleAdmin}
	decision := family.ReviewJoinRequest{RequestID: joined.Request.ID, Decision: "approve"}
	approved, err := service.ReviewJoinRequest(ctx, "admin", created.Family.ID, decision)
	if err != nil || approved.Request == nil || approved.Request.Status != family.JoinApproved ||
		approved.Request.ReviewedBy != "admin" || f.current["member"] != created.Family.ID ||
		members.values[key(created.Family.ID, "member")].Role != family.RoleMember {
		t.Fatalf("admin approval failed: %+v %v", approved, err)
	}
	decision.Decision = "reject"
	_, err = service.ReviewJoinRequest(ctx, "owner", created.Family.ID, decision)
	expectCode(t, err, family.CodeConflict)
	result, err := service.LatestJoinRequest(ctx, "member")
	if err != nil || result.Request == nil || result.Request.Status != family.JoinApproved {
		t.Fatalf("changed reviewed decision: %+v %v", result, err)
	}
}

func TestMemberCannotCreateInviteAndAllRolesCanView(t *testing.T) {
	service, _, members, _ := newFamilyService(t)
	created, _ := service.CreateFamily(context.Background(), "owner", family.CreateFamilyRequest{Name: "Home"})
	members.values[key(created.Family.ID, "member")] = family.Membership{FamilyID: created.Family.ID, UserID: "member", Role: family.RoleMember}
	if _, err := service.CreateInvite(context.Background(), "member", created.Family.ID, family.CreateInviteRequest{ExpiresInHours: 1, MaxUses: 1}); err == nil {
		t.Fatal("member created an invite")
	}
	listed, err := service.ListMembers(context.Background(), "member", created.Family.ID)
	if err != nil || len(listed.Members) != 1 {
		t.Fatalf("member list = %+v, err=%v", listed, err)
	}
	if members.listed != created.Family.ID {
		t.Fatalf("member list was not family scoped: %q", members.listed)
	}
}

func TestRoleMatrix(t *testing.T) {
	for _, role := range []family.Role{family.RoleOwner, family.RoleAdmin, family.RoleMember} {
		if !family.Authorize(role, family.PermissionView) {
			t.Fatalf("%s cannot view", role)
		}
	}
	if family.Authorize(family.RoleMember, family.PermissionCreateInvite) {
		t.Fatal("member can create invite")
	}
	if !family.Authorize(family.RoleAdmin, family.PermissionCreateInvite) || !family.Authorize(family.RoleOwner, family.PermissionRenameFamily) {
		t.Fatal("owner/admin permissions incorrect")
	}
	if family.Authorize(family.RoleAdmin, family.PermissionRenameFamily) {
		t.Fatal("admin can rename family")
	}
}

func expectCode(t *testing.T, err error, code family.ErrorCode) {
	t.Helper()
	var serviceError *family.ServiceError
	if !errors.As(err, &serviceError) || serviceError.Code != code {
		t.Fatalf("got %v, want %s", err, code)
	}
}

func TestReviewRejectsInvalidDecisionsAndUnprivilegedActors(t *testing.T) {
	ctx := context.Background()
	service, f, members, _ := newFamilyService(t)
	created, err := service.CreateFamily(ctx, "owner", family.CreateFamilyRequest{Name: "Home"})
	if err != nil {
		t.Fatal(err)
	}
	id := created.Family.ID
	members.values[key(id, "owner")] = created.Membership
	members.values[key(id, "member")] = family.Membership{UserID: "member", Role: family.RoleMember}
	invite, err := service.CreateInvite(ctx, "owner", id, family.CreateInviteRequest{ExpiresInHours: 1, MaxUses: 1})
	if err != nil {
		t.Fatal(err)
	}
	submission, err := service.Join(ctx, "applicant", family.JoinFamilyRequest{Code: invite.Code})
	if err != nil || submission.Request == nil {
		t.Fatalf("application: %+v %v", submission, err)
	}
	review := family.ReviewJoinRequest{RequestID: submission.Request.ID, Decision: "reject"}
	for _, actor := range []string{"member", "applicant", "outsider"} {
		_, err = service.ListJoinRequests(ctx, actor, id)
		expectCode(t, err, family.CodeForbidden)
		_, err = service.ReviewJoinRequest(ctx, actor, id, review)
		expectCode(t, err, family.CodeForbidden)
	}
	for _, invalid := range []family.ReviewJoinRequest{
		{RequestID: "invalid", Decision: "approve"},
		{RequestID: review.RequestID, Decision: "approved"},
		{RequestID: review.RequestID},
	} {
		_, err = service.ReviewJoinRequest(ctx, "owner", id, invalid)
		expectCode(t, err, family.CodeValidation)
	}
	result, err := service.ReviewJoinRequest(ctx, "owner", id, review)
	if err != nil || result.Request == nil || result.Request.Status != family.JoinRejected ||
		result.Request.ReviewedBy != "owner" || f.current["applicant"] != "" || len(members.values) != 2 {
		t.Fatalf("rejection: %+v %v", result, err)
	}
	_, err = service.Join(ctx, "applicant", family.JoinFamilyRequest{Code: invite.Code})
	expectCode(t, err, family.CodeInviteExhausted)
	list, err := service.ListJoinRequests(ctx, "owner", id)
	if err != nil || list.Requests == nil || len(list.Requests) != 0 {
		t.Fatalf("reviewed request still pending: %+v %v", list, err)
	}
}

func TestMemberManagementEnforcesTargetRolesAndNoSelfChanges(t *testing.T) {
	ctx := context.Background()
	service, _, members, _ := newFamilyService(t)
	const (
		owner  = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
		admin  = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
		member = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
		peer   = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
	)
	for user, role := range map[string]family.Role{
		owner: family.RoleOwner, admin: family.RoleAdmin, peer: family.RoleAdmin, member: family.RoleMember,
	} {
		members.values[key("home", user)] = family.Membership{FamilyID: "home", UserID: user, Role: role}
	}
	set := func(actor, target string, role family.Role) error {
		return service.SetMemberRole(ctx, actor, "home", family.SetMemberRoleRequest{UserID: target, Role: role})
	}
	remove := func(actor, target string) error {
		return service.RemoveMember(ctx, actor, "home", family.RemoveMemberRequest{UserID: target})
	}
	expectCode(t, set(owner, owner, family.RoleAdmin), family.CodeForbidden)
	expectCode(t, set(owner, member, family.RoleOwner), family.CodeValidation)
	expectCode(t, set(owner, "invalid", family.RoleAdmin), family.CodeValidation)
	expectCode(t, set(admin, member, family.RoleAdmin), family.CodeForbidden)
	expectCode(t, set(member, admin, family.RoleMember), family.CodeForbidden)
	expectCode(t, remove(owner, owner), family.CodeForbidden)
	expectCode(t, remove(admin, admin), family.CodeForbidden)
	expectCode(t, remove(admin, owner), family.CodeForbidden)
	expectCode(t, remove(admin, peer), family.CodeForbidden)
	expectCode(t, remove(member, peer), family.CodeForbidden)
	if len(members.values) != 4 || members.values[key("home", member)].Role != family.RoleMember {
		t.Fatal("denied operation changed a membership")
	}
	for _, role := range []family.Role{family.RoleAdmin, family.RoleMember} {
		if err := set(owner, member, role); err != nil || members.values[key("home", member)].Role != role {
			t.Fatalf("owner set role %s: %v", role, err)
		}
	}
	if err := remove(admin, member); err != nil {
		t.Fatal(err)
	}
	if err := remove(owner, peer); err != nil || len(members.values) != 2 {
		t.Fatalf("unexpected remaining members: %+v %v", members.values, err)
	}
}
