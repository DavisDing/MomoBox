package family

import "time"

type CreateFamilyRequest struct {
	Name string `json:"name"`
	TimeZone string `json:"time_zone,omitempty"`
}

type FamilyResponse struct {
	Family     Family     `json:"family"`
	Membership Membership `json:"membership"`
}

type CreateInviteRequest struct {
	ExpiresInHours int `json:"expires_in_hours"`
	MaxUses        int `json:"max_uses"`
}

type InviteResponse struct {
	InviteID      string    `json:"invite_id"`
	Code          string    `json:"code"`
	ExpiresAt     time.Time `json:"expires_at"`
	RemainingUses int       `json:"remaining_uses"`
}

type JoinFamilyRequest struct {
	Code string `json:"code"`
}

type JoinRequestResponse struct {
	Request *JoinRequest `json:"request"`
}

type JoinRequestsResponse struct {
	Requests []JoinRequest `json:"requests"`
}

type ReviewJoinRequest struct {
	RequestID string `json:"request_id"`
	Decision  string `json:"decision"`
}

type SetMemberRoleRequest struct {
	UserID string `json:"user_id"`
	Role   Role   `json:"role"`
}

type RemoveMemberRequest struct {
	UserID string `json:"user_id"`
}

type MembersResponse struct {
	Members []FamilyMember `json:"members"`
}
