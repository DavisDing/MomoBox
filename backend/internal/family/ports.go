package family

import (
	"context"
	"time"
)

type IDGenerator interface{ NewID() (string, error) }
type CodeGenerator interface{ NewCode() (string, error) }
type Clock interface{ Now() time.Time }

type FamilyRepository interface {
	// CreateWithOwner commits the family, owner and current family together.
	CreateWithOwner(ctx context.Context, family Family, owner Membership) error
	FindCurrentForUser(ctx context.Context, userID string) (Family, Membership, error)
}

type MembershipRepository interface {
	Find(ctx context.Context, familyID, userID string) (Membership, error)
	List(ctx context.Context, familyID string) ([]FamilyMember, error)
	// Recheck both active memberships and the role matrix in the write transaction.
	SetMemberRole(ctx context.Context, familyID, actorID, targetID string, role Role) error
	RemoveMember(ctx context.Context, familyID, actorID, targetID string) error
}

type InviteRepository interface {
	Create(ctx context.Context, invite Invite) error
}

// Application consumes one invitation use. Only a successful review may
// activate membership and select the family in the same transaction.
type FamilyJoinRepository interface {
	JoinWithInvite(ctx context.Context, codeHash, userID string, now time.Time) (JoinRequest, error)
	LatestJoinRequest(ctx context.Context, userID string) (JoinRequest, error)
	ListJoinRequests(ctx context.Context, familyID, actorID string) ([]JoinRequest, error)
	ReviewJoinRequest(ctx context.Context, familyID, actorID, requestID string, approve bool, now time.Time) (JoinRequest, error)
}
