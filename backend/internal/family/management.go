package family

import (
	"context"
	"regexp"
	"strings"
	"unicode/utf8"
)

var resourceID = regexp.MustCompile(`(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func (s *Service) Join(ctx context.Context, userID string, input JoinFamilyRequest) (JoinRequestResponse, error) {
	if strings.TrimSpace(userID) == "" {
		return JoinRequestResponse{}, newError(CodeUnauthorized, "user is required")
	}
	code := strings.TrimSpace(input.Code)
	if n := utf8.RuneCountInString(code); n < 8 || n > 128 {
		return JoinRequestResponse{}, newError(CodeValidation, "invite code is invalid")
	}
	// Check pending requests and available uses under the same lock. A retry
	// may refer to the invitation whose final use created this very request.
	request, err := s.joiner.JoinWithInvite(ctx, s.inviteHash.Hash(code), userID, s.clock.Now())
	if err != nil {
		return JoinRequestResponse{}, err
	}
	return JoinRequestResponse{Request: &request}, nil
}

func (s *Service) LatestJoinRequest(ctx context.Context, userID string) (JoinRequestResponse, error) {
	if strings.TrimSpace(userID) == "" {
		return JoinRequestResponse{}, newError(CodeUnauthorized, "user is required")
	}
	request, err := s.joiner.LatestJoinRequest(ctx, userID)
	if err != nil || request.ID == "" {
		return JoinRequestResponse{}, err
	}
	return JoinRequestResponse{Request: &request}, nil
}

func (s *Service) requireReviewer(ctx context.Context, actorID, familyID string) error {
	membership, err := s.requireMembership(ctx, familyID, actorID)
	if err != nil {
		return err
	}
	if !CanReviewJoinRequests(membership.Role) {
		return newError(CodeForbidden, "family reviewer required")
	}
	return nil
}

func (s *Service) ListJoinRequests(ctx context.Context, actorID, familyID string) (JoinRequestsResponse, error) {
	if err := s.requireReviewer(ctx, actorID, familyID); err != nil {
		return JoinRequestsResponse{}, err
	}
	requests, err := s.joiner.ListJoinRequests(ctx, familyID, actorID)
	if err != nil {
		return JoinRequestsResponse{}, err
	}
	if requests == nil {
		requests = []JoinRequest{}
	}
	return JoinRequestsResponse{Requests: requests}, nil
}

func (s *Service) ReviewJoinRequest(ctx context.Context, actorID, familyID string, input ReviewJoinRequest) (JoinRequestResponse, error) {
	if err := s.requireReviewer(ctx, actorID, familyID); err != nil {
		return JoinRequestResponse{}, err
	}
	if !resourceID.MatchString(input.RequestID) || (input.Decision != "approve" && input.Decision != "reject") {
		return JoinRequestResponse{}, newError(CodeValidation, "request_id and review decision are required")
	}
	request, err := s.joiner.ReviewJoinRequest(ctx, familyID, actorID, input.RequestID, input.Decision == "approve", s.clock.Now())
	if err != nil {
		return JoinRequestResponse{}, err
	}
	return JoinRequestResponse{Request: &request}, nil
}

func (s *Service) memberRoles(ctx context.Context, actorID, familyID, targetID string, permission Permission) (Role, Role, error) {
	actor, err := s.requireMembership(ctx, familyID, actorID)
	if err != nil {
		return "", "", err
	}
	if !Authorize(actor.Role, permission) || strings.EqualFold(actorID, targetID) {
		return "", "", newError(CodeForbidden, "member change is not permitted")
	}
	if !resourceID.MatchString(targetID) {
		return "", "", newError(CodeValidation, "user_id must be a UUID")
	}
	target, err := s.requireMembership(ctx, familyID, targetID)
	if err != nil {
		return "", "", err
	}
	return actor.Role, target.Role, nil
}

func (s *Service) SetMemberRole(ctx context.Context, actorID, familyID string, input SetMemberRoleRequest) error {
	actor, target, err := s.memberRoles(ctx, actorID, familyID, input.UserID, PermissionSetRole)
	if err != nil {
		return err
	}
	if input.Role != RoleAdmin && input.Role != RoleMember {
		return newError(CodeValidation, "role must be admin or member")
	}
	if !CanSetMemberRole(actor, target, input.Role) {
		return newError(CodeForbidden, "cannot change this member's role")
	}
	return s.memberships.SetMemberRole(ctx, familyID, actorID, input.UserID, input.Role)
}

func (s *Service) RemoveMember(ctx context.Context, actorID, familyID string, input RemoveMemberRequest) error {
	actor, target, err := s.memberRoles(ctx, actorID, familyID, input.UserID, PermissionRemoveMember)
	if err != nil {
		return err
	}
	if !CanRemoveMember(actor, target) {
		return newError(CodeForbidden, "cannot remove this member")
	}
	return s.memberships.RemoveMember(ctx, familyID, actorID, input.UserID)
}
