package httpapi

import (
	"context"
	"time"

	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/family"
	homeassistant "github.com/momobox/backend/internal/homeassistant"
	"github.com/momobox/backend/internal/processing"
	syncservice "github.com/momobox/backend/internal/sync"
	"github.com/momobox/backend/internal/syncdevice"
)

// ClaimsVerifier is the HTTP boundary for bearer-token verification. Keeping
// verification injected prevents handlers from knowing the signing algorithm,
// secret storage, or token implementation.
type ClaimsVerifier interface {
	Verify(token string, now time.Time) (auth.AccessTokenClaims, error)
}

// Dependencies contains application services. Local interfaces make the HTTP
// adapter easy to test and let concrete domain services satisfy it directly.
type ClaimsAuthorizer interface {
	AuthorizeClaims(context.Context, auth.AccessTokenClaims) (auth.AccessTokenClaims, error)
}

type Dependencies struct {
	Processing    *processing.Service
	HAEvents      HAObservationService
	Limits        *RateLimits
	Auth          AuthService
	Family        FamilyService
	Devices       DeviceService
	Sync          SyncService
	HomeAssistant HomeAssistantService
	Verifier      ClaimsVerifier
	Authorizer    ClaimsAuthorizer
	Config        Config
}

type AuthService interface {
	Register(context.Context, auth.RegisterRequest) (auth.AuthResponse, error)
	Login(context.Context, auth.LoginRequest) (auth.AuthResponse, error)
	Refresh(context.Context, auth.RefreshRequest) (auth.AuthResponse, error)
	Logout(context.Context, auth.AccessTokenClaims, auth.RefreshRequest) error
	LogoutAll(context.Context, auth.AccessTokenClaims) error
	CurrentUser(context.Context, string) (auth.MeResponse, error)
}

type FamilyService interface {
	CreateFamily(context.Context, string, family.CreateFamilyRequest) (family.FamilyResponse, error)
	CurrentFamily(context.Context, string) (family.FamilyResponse, error)
	CreateInvite(context.Context, string, string, family.CreateInviteRequest) (family.InviteResponse, error)
	Join(context.Context, string, family.JoinFamilyRequest) (family.JoinRequestResponse, error)
	LatestJoinRequest(context.Context, string) (family.JoinRequestResponse, error)
	ListJoinRequests(context.Context, string, string) (family.JoinRequestsResponse, error)
	ReviewJoinRequest(context.Context, string, string, family.ReviewJoinRequest) (family.JoinRequestResponse, error)
	ListMembers(context.Context, string, string) (family.MembersResponse, error)
	SetMemberRole(context.Context, string, string, family.SetMemberRoleRequest) error
	RemoveMember(context.Context, string, string, family.RemoveMemberRequest) error
}

type DeviceService interface {
	Register(context.Context, syncdevice.Actor, syncdevice.RegisterDeviceRequest) (syncdevice.SyncDeviceDTO, error)
	ListResponse(context.Context, syncdevice.Actor) (syncdevice.DeviceListResponse, error)
	Revoke(context.Context, syncdevice.Actor, string) error
}

type SyncService interface {
	Bootstrap(context.Context, syncservice.BootstrapRequest) (syncservice.BootstrapResponse, error)
	ConfirmBootstrap(context.Context, syncservice.BootstrapConfirmRequest) (syncservice.BootstrapConfirmResponse, error)
	Pull(context.Context, syncservice.PullRequest) (syncservice.PullResponse, error)
	Push(context.Context, syncservice.PushRequest) (syncservice.PushResponse, error)
	ListConflicts(context.Context, syncservice.ConflictListRequest) (syncservice.ConflictListResponse, error)
	GetConflict(context.Context, string, string) (syncservice.SyncConflict, error)
	ResolveConflict(context.Context, syncservice.ConflictResolveRequest) (syncservice.ConflictResolveResponse, error)
}

type HomeAssistantService interface {
	CreateIntegration(context.Context, homeassistant.Actor, homeassistant.AddIntegrationRequest) (homeassistant.IntegrationDTO, error)
	ListIntegrations(context.Context, homeassistant.Actor) ([]homeassistant.IntegrationDTO, error)
	UpdateIntegration(context.Context, homeassistant.Actor, string, homeassistant.UpdateIntegrationRequest) (homeassistant.IntegrationDTO, error)
	DeleteIntegration(context.Context, homeassistant.Actor, string) error
	TestIntegration(context.Context, homeassistant.Actor, string) (homeassistant.ConnectionTestDTO, error)
	ProbeConnection(context.Context, homeassistant.Actor, homeassistant.ConnectionProbe) (homeassistant.ConnectionTestDTO, error)
	Discover(context.Context, homeassistant.Actor, string) (homeassistant.DiscoveryDTO, error)
	ReviewDiscovery(context.Context, homeassistant.Actor, string, *string) (homeassistant.DiscoveryDTO, error)
	ListEntities(context.Context, homeassistant.Actor, string, bool) ([]homeassistant.EntityDTO, error)
	Fusion(context.Context, homeassistant.Actor, string) (homeassistant.FusionView, error)
	SetFloorAccess(context.Context, homeassistant.Actor, string, homeassistant.FloorGrant) error
	ChangeLayout(context.Context, homeassistant.Actor, string, homeassistant.LayoutRequest) error
	ListEntityCatalog(context.Context, homeassistant.Actor, string) ([]homeassistant.EntityDTO, error)
	GetState(context.Context, homeassistant.Actor, string, string) (homeassistant.StateDTO, error)
	ExecuteCommand(context.Context, homeassistant.Actor, string, string, homeassistant.CommandRequest) (homeassistant.CommandDTO, error)
	ReviewGrants(context.Context, homeassistant.Actor, homeassistant.GrantRequest) (homeassistant.GrantResult, error)
	ListPermissions(context.Context, homeassistant.Actor) ([]homeassistant.PermissionDTO, error)
	UpdateDevicePermissions(context.Context, homeassistant.Actor, []homeassistant.PermissionRequest) error
	ListConsumableGroups(context.Context, homeassistant.Actor) ([]homeassistant.ConsumableGroup, error)
	SaveConsumableGroup(context.Context, homeassistant.Actor, homeassistant.ConsumableGroup) (homeassistant.ConsumableGroup, error)
	ListConsumableRecipes(context.Context, homeassistant.Actor) ([]homeassistant.ConsumableRecipe, error)
	SaveConsumableRecipe(context.Context, homeassistant.Actor, homeassistant.ConsumableRecipe) (homeassistant.ConsumableRecipe, error)
	ListLinkageRules(context.Context, homeassistant.Actor) ([]homeassistant.LinkageRule, error)
	SaveLinkageRule(context.Context, homeassistant.Actor, homeassistant.LinkageRule) (homeassistant.LinkageRule, error)
	ListLinkageSuggestions(context.Context, homeassistant.Actor, homeassistant.LinkageSuggestionStatus) ([]homeassistant.LinkageSuggestion, error)
	ProcessHAEvent(context.Context, homeassistant.Actor, homeassistant.HAEvent) (homeassistant.EventProcessResult, error)
	ResolveLinkageSuggestion(context.Context, homeassistant.Actor, string, homeassistant.SuggestionDecision) (homeassistant.LinkageSuggestion, error)
}

// Config contains adapter-only limits and clock behavior. It intentionally does
// not duplicate platform configuration.
type Config struct {
	MaxRequestBodyBytes int64
	Now                 func() time.Time
}

const defaultMaxRequestBodyBytes int64 = 1 << 20
