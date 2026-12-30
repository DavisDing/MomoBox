package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/family"
	"github.com/momobox/backend/internal/homeassistant"
	"github.com/momobox/backend/internal/httpapi"
	"github.com/momobox/backend/internal/platform"
	"github.com/momobox/backend/internal/processing"
	"github.com/momobox/backend/internal/securetoken"
	"github.com/momobox/backend/internal/store/authpostgres"
	"github.com/momobox/backend/internal/store/familypostgres"
	"github.com/momobox/backend/internal/store/hahttp"
	"github.com/momobox/backend/internal/store/hapostgres"
	"github.com/momobox/backend/internal/store/syncpostgres"
	syncservice "github.com/momobox/backend/internal/sync"
	"github.com/momobox/backend/internal/syncdevice"
)

const databaseStartupTimeout = 10 * time.Second

type systemClock struct{}

func (systemClock) Now() time.Time { return time.Now().UTC() }

// homeAssistantIntegrationRepository keeps the existing integration adapter
// while exposing the phase-four automation repository through the domain
// service's optional provider hook. This is composition-root wiring only; the
// HA repository and domain packages remain unchanged.
type homeAssistantIntegrationRepository struct {
	base       *hapostgres.IntegrationRepository
	automation *hapostgres.AutomationRepository
}

func (r *homeAssistantIntegrationRepository) Create(ctx context.Context, value homeassistant.Integration) error {
	return r.base.Create(ctx, value)
}
func (r *homeAssistantIntegrationRepository) Get(ctx context.Context, familyID, integrationID string) (homeassistant.Integration, error) {
	return r.base.Get(ctx, familyID, integrationID)
}
func (r *homeAssistantIntegrationRepository) List(ctx context.Context, familyID string) ([]homeassistant.Integration, error) {
	return r.base.List(ctx, familyID)
}
func (r *homeAssistantIntegrationRepository) Update(ctx context.Context, familyID string, value homeassistant.Integration) error {
	return r.base.Update(ctx, familyID, value)
}
func (r *homeAssistantIntegrationRepository) Delete(ctx context.Context, familyID, integrationID string) error {
	return r.base.Delete(ctx, familyID, integrationID)
}
func (r *homeAssistantIntegrationRepository) AutomationRepository() homeassistant.AutomationRepository {
	return r.automation
}

type homeAssistantActorContextKey struct{}

func contextWithHomeAssistantActor(ctx context.Context, actor homeassistant.Actor) context.Context {
	return context.WithValue(ctx, homeAssistantActorContextKey{}, strings.TrimSpace(actor.UserID))
}

func homeAssistantActorResolver(ctx context.Context) (string, error) {
	actorID, ok := ctx.Value(homeAssistantActorContextKey{}).(string)
	if !ok || strings.TrimSpace(actorID) == "" {
		return "", errors.New("trusted Home Assistant actor is missing from context")
	}
	return actorID, nil
}

type homeAssistantApplication interface {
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
	UpdatePermission(context.Context, homeassistant.Actor, homeassistant.PermissionRequest) (homeassistant.PermissionDTO, error)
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

// attributedHomeAssistantService is the only Home Assistant service exposed by
// the production composition root. It derives repository attribution from the
// already-authenticated Actor and stores it under a private context key that no
// HTTP payload or external package can forge.
type attributedHomeAssistantService struct {
	service homeAssistantApplication
}

func (s *attributedHomeAssistantService) CreateIntegration(ctx context.Context, actor homeassistant.Actor, request homeassistant.AddIntegrationRequest) (homeassistant.IntegrationDTO, error) {
	return s.service.CreateIntegration(contextWithHomeAssistantActor(ctx, actor), actor, request)
}

func (s *attributedHomeAssistantService) ListIntegrations(ctx context.Context, actor homeassistant.Actor) ([]homeassistant.IntegrationDTO, error) {
	return s.service.ListIntegrations(contextWithHomeAssistantActor(ctx, actor), actor)
}

func (s *attributedHomeAssistantService) UpdateIntegration(ctx context.Context, actor homeassistant.Actor, integrationID string, request homeassistant.UpdateIntegrationRequest) (homeassistant.IntegrationDTO, error) {
	return s.service.UpdateIntegration(contextWithHomeAssistantActor(ctx, actor), actor, integrationID, request)
}

func (s *attributedHomeAssistantService) DeleteIntegration(ctx context.Context, actor homeassistant.Actor, integrationID string) error {
	return s.service.DeleteIntegration(contextWithHomeAssistantActor(ctx, actor), actor, integrationID)
}

func (s *attributedHomeAssistantService) ProbeConnection(ctx context.Context, actor homeassistant.Actor, request homeassistant.ConnectionProbe) (homeassistant.ConnectionTestDTO, error) {
	return s.service.ProbeConnection(contextWithHomeAssistantActor(ctx, actor), actor, request)
}

func (s *attributedHomeAssistantService) TestIntegration(ctx context.Context, actor homeassistant.Actor, integrationID string) (homeassistant.ConnectionTestDTO, error) {
	return s.service.TestIntegration(contextWithHomeAssistantActor(ctx, actor), actor, integrationID)
}

func (s *attributedHomeAssistantService) ReviewDiscovery(ctx context.Context, actor homeassistant.Actor, integrationID string, revision *string) (homeassistant.DiscoveryDTO, error) {
	return s.service.ReviewDiscovery(contextWithHomeAssistantActor(ctx, actor), actor, integrationID, revision)
}

func (s *attributedHomeAssistantService) Discover(ctx context.Context, actor homeassistant.Actor, integrationID string) (homeassistant.DiscoveryDTO, error) {
	return s.service.Discover(contextWithHomeAssistantActor(ctx, actor), actor, integrationID)
}

func (s *attributedHomeAssistantService) ListEntities(ctx context.Context, actor homeassistant.Actor, integrationID string, visibleOnly bool) ([]homeassistant.EntityDTO, error) {
	return s.service.ListEntities(contextWithHomeAssistantActor(ctx, actor), actor, integrationID, visibleOnly)
}

func (s *attributedHomeAssistantService) ChangeLayout(ctx context.Context, actor homeassistant.Actor, integrationID string, req homeassistant.LayoutRequest) error {
	return s.service.ChangeLayout(contextWithHomeAssistantActor(ctx, actor), actor, integrationID, req)
}

func (s *attributedHomeAssistantService) ListEntityCatalog(ctx context.Context, actor homeassistant.Actor, integrationID string) ([]homeassistant.EntityDTO, error) {
	return s.service.ListEntityCatalog(contextWithHomeAssistantActor(ctx, actor), actor, integrationID)
}

func (s *attributedHomeAssistantService) GetState(ctx context.Context, actor homeassistant.Actor, integrationID, entityID string) (homeassistant.StateDTO, error) {
	return s.service.GetState(contextWithHomeAssistantActor(ctx, actor), actor, integrationID, entityID)
}

func (s *attributedHomeAssistantService) ExecuteCommand(ctx context.Context, actor homeassistant.Actor, integrationID, entityID string, request homeassistant.CommandRequest) (homeassistant.CommandDTO, error) {
	return s.service.ExecuteCommand(contextWithHomeAssistantActor(ctx, actor), actor, integrationID, entityID, request)
}

func (s *attributedHomeAssistantService) ReviewGrants(ctx context.Context, actor homeassistant.Actor, request homeassistant.GrantRequest) (homeassistant.GrantResult, error) {
	return s.service.ReviewGrants(contextWithHomeAssistantActor(ctx, actor), actor, request)
}

func (s *attributedHomeAssistantService) ListPermissions(ctx context.Context, actor homeassistant.Actor) ([]homeassistant.PermissionDTO, error) {
	return s.service.ListPermissions(contextWithHomeAssistantActor(ctx, actor), actor)
}

func (s *attributedHomeAssistantService) UpdateDevicePermissions(ctx context.Context, actor homeassistant.Actor, requests []homeassistant.PermissionRequest) error {
	return s.service.UpdateDevicePermissions(contextWithHomeAssistantActor(ctx, actor), actor, requests)
}

func (s *attributedHomeAssistantService) UpdatePermission(ctx context.Context, actor homeassistant.Actor, request homeassistant.PermissionRequest) (homeassistant.PermissionDTO, error) {
	return s.service.UpdatePermission(contextWithHomeAssistantActor(ctx, actor), actor, request)
}

func (s *attributedHomeAssistantService) ListConsumableGroups(ctx context.Context, actor homeassistant.Actor) ([]homeassistant.ConsumableGroup, error) {
	return s.service.ListConsumableGroups(contextWithHomeAssistantActor(ctx, actor), actor)
}

func (s *attributedHomeAssistantService) SaveConsumableGroup(ctx context.Context, actor homeassistant.Actor, value homeassistant.ConsumableGroup) (homeassistant.ConsumableGroup, error) {
	return s.service.SaveConsumableGroup(contextWithHomeAssistantActor(ctx, actor), actor, value)
}

func (s *attributedHomeAssistantService) ListConsumableRecipes(ctx context.Context, actor homeassistant.Actor) ([]homeassistant.ConsumableRecipe, error) {
	return s.service.ListConsumableRecipes(contextWithHomeAssistantActor(ctx, actor), actor)
}

func (s *attributedHomeAssistantService) SaveConsumableRecipe(ctx context.Context, actor homeassistant.Actor, value homeassistant.ConsumableRecipe) (homeassistant.ConsumableRecipe, error) {
	return s.service.SaveConsumableRecipe(contextWithHomeAssistantActor(ctx, actor), actor, value)
}

func (s *attributedHomeAssistantService) ListLinkageRules(ctx context.Context, actor homeassistant.Actor) ([]homeassistant.LinkageRule, error) {
	return s.service.ListLinkageRules(contextWithHomeAssistantActor(ctx, actor), actor)
}

func (s *attributedHomeAssistantService) SaveLinkageRule(ctx context.Context, actor homeassistant.Actor, value homeassistant.LinkageRule) (homeassistant.LinkageRule, error) {
	return s.service.SaveLinkageRule(contextWithHomeAssistantActor(ctx, actor), actor, value)
}

func (s *attributedHomeAssistantService) ListLinkageSuggestions(ctx context.Context, actor homeassistant.Actor, status homeassistant.LinkageSuggestionStatus) ([]homeassistant.LinkageSuggestion, error) {
	return s.service.ListLinkageSuggestions(contextWithHomeAssistantActor(ctx, actor), actor, status)
}

func (s *attributedHomeAssistantService) ProcessHAEvent(ctx context.Context, actor homeassistant.Actor, event homeassistant.HAEvent) (homeassistant.EventProcessResult, error) {
	return s.service.ProcessHAEvent(contextWithHomeAssistantActor(ctx, actor), actor, event)
}

func (s *attributedHomeAssistantService) ResolveLinkageSuggestion(ctx context.Context, actor homeassistant.Actor, suggestionID string, decision homeassistant.SuggestionDecision) (homeassistant.LinkageSuggestion, error) {
	return s.service.ResolveLinkageSuggestion(contextWithHomeAssistantActor(ctx, actor), actor, suggestionID, decision)
}

type familyMembershipFinder interface {
	Find(context.Context, string, string) (family.Membership, error)
}

type homeAssistantRoleResolver struct {
	memberships familyMembershipFinder
}

func (r homeAssistantRoleResolver) ResolveSyncRole(ctx context.Context, familyID, userID string) (homeassistant.Role, error) {
	if r.memberships == nil {
		return "", errors.New("Home Assistant sync role resolver is not configured")
	}
	membership, err := r.memberships.Find(ctx, familyID, userID)
	if err != nil {
		return "", fmt.Errorf("resolve Home Assistant sync membership: %w", err)
	}
	if membership.FamilyID != familyID || membership.UserID != userID {
		return "", errors.New("resolved Home Assistant sync membership is outside actor scope")
	}
	switch membership.Role {
	case family.RoleOwner:
		return homeassistant.RoleOwner, nil
	case family.RoleAdmin:
		return homeassistant.RoleAdmin, nil
	case family.RoleMember:
		return homeassistant.RoleMember, nil
	default:
		return "", fmt.Errorf("unsupported family role %q", membership.Role)
	}
}

var (
	_ httpapi.HomeAssistantService     = (*attributedHomeAssistantService)(nil)
	_ homeassistant.SyncCommandService = (*attributedHomeAssistantService)(nil)
	_ homeassistant.SyncRoleResolver   = homeAssistantRoleResolver{}
)

func main() {
	if err := run(context.Background(), os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string) error {
	command := "serve"
	if len(args) > 0 {
		command = args[0]
	}
	switch command {
	case "start":
		return start(ctx)
	case "serve":
		return serve(ctx)
	case "migrate":
		return migrate(ctx)
	case "revoke-sessions":
		return revokeSessions(ctx, args[1:])
	case "schema-check":
		return schemaCheck(ctx)
	case "healthcheck":
		return healthcheck(ctx)
	case "help", "-h", "--help":
		fmt.Println("usage: momo-backend [start|serve|migrate|schema-check|healthcheck|revoke-sessions]")
		return nil
	default:
		return fmt.Errorf("unknown command %q (expected start, serve, migrate, schema-check, revoke-sessions, or healthcheck)", command)
	}
}

func serve(ctx context.Context) error {
	if strings.TrimSpace(os.Getenv("DATABASE_URL")) == "" {
		return errors.New("serve requires DATABASE_URL")
	}
	cfg, err := platform.LoadConfig()
	if err != nil {
		return fmt.Errorf("load config: %w", err)
	}

	ctx, stop := signal.NotifyContext(ctx, syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	db, err := platform.OpenPostgresSQL(cfg.DatabaseURL)
	if err != nil {
		return fmt.Errorf("open database: %w", err)
	}
	defer db.Close()

	startupCtx, cancelStartup := context.WithTimeout(ctx, databaseStartupTimeout)
	defer cancelStartup()
	if err := db.PingContext(startupCtx); err != nil {
		return fmt.Errorf("connect database: %w", err)
	}
	if err := platform.CheckMigrationSchema(startupCtx, os.Getenv("MIGRATIONS_DIR"), func(ctx context.Context) ([]platform.MigrationRecord, error) {
		return platform.ReadMigrationSchema(ctx, db)
	}); err != nil {
		// Do not log raw database errors/DSNs or start serving an older restore.
		return errors.New("database schema is not ready; verify this image's migration ledger before serving")
	}

	limits, err := httpapi.NewRateLimits(db, os.Getenv("MOMO_TRUSTED_PROXIES"))
	if err != nil {
		return err
	}
	authRepositories := authpostgres.NewRepositories(db)
	familyRepositories := familypostgres.NewRepositories(db)
	clock := systemClock{}
	issuer := auth.HMACJWTIssuer{
		Secret:    []byte(cfg.JWTSecret),
		AccessTTL: cfg.AccessTokenTTL,
	}
	authService, err := auth.NewService(
		authRepositories.Users,
		authRepositories.RefreshTokens,
		familyRepositories.Memberships,
		authRepositories.Devices,
		auth.BcryptPasswordHasher{},
		issuer,
		auth.SecureRandomTokenSource{},
		auth.SecureIDGenerator{},
		clock,
		auth.ServiceConfig{
			RegistrationMode: auth.RegistrationMode(cfg.RegistrationMode),
			RefreshRetryAfter: limits.RefreshRetryAfter,
			AccessTokenTTL:   cfg.AccessTokenTTL,
			RefreshTokenTTL:  cfg.RefreshTokenTTL,
			RefreshPepper:    []byte(cfg.RefreshTokenPepper),
		},
	)
	if err != nil {
		return fmt.Errorf("compose auth service: %w", err)
	}

	invitePepper := sha256.Sum256([]byte("momobox/family-invite/v1\x00" + cfg.RefreshTokenPepper))
	familyService, err := family.NewService(
		familyRepositories.Families,
		familyRepositories.Memberships,
		familyRepositories.Invites,
		familyRepositories.Joiner,
		auth.SecureIDGenerator{},
		family.SecureInviteCodeGenerator{},
		clock,
		invitePepper[:],
	)
	if err != nil {
		return fmt.Errorf("compose family service: %w", err)
	}

	deviceService := syncdevice.NewService(authRepositories.SyncDevices, nil)

	tokenCipher, err := securetoken.NewAESGCM([]byte(cfg.HATokenEncryptionKey))
	if err != nil {
		return fmt.Errorf("compose Home Assistant token cipher: %w", err)
	}
	haRepositories := hapostgres.NewRepositories(db, homeAssistantActorResolver)
	haIntegrationRepository := &homeAssistantIntegrationRepository{
		base:       haRepositories.Integrations,
		automation: hapostgres.NewAutomationRepository(db),
	}
	haClient := hahttp.New(nil)
	haDomainService := homeassistant.NewService(
		haIntegrationRepository,
		haRepositories.Devices,
		haRepositories.Entities,
		haRepositories.Permissions,
		haRepositories.Audit,
		tokenCipher,
		haClient,
	)
	haDomainService.Executions = hapostgres.NewCommandExecutionRepository(db)
	haService := &attributedHomeAssistantService{service: haDomainService}

	haSyncExecutor := homeassistant.NewSyncExecutor(
		haService,
		homeAssistantRoleResolver{memberships: familyRepositories.Memberships},
	)
	syncRepository := syncpostgres.New(db, syncpostgres.WithHomeAssistantExecutor(haSyncExecutor))
	syncService := syncservice.NewService(syncRepository)

	haEvents := hapostgres.NewEventRepository(db)
	businessRoutes := httpapi.NewRouter(httpapi.Dependencies{
		Processing:    processing.New(db, processing.AIFromEnv()),
		HAEvents:      haEvents,
		Limits:        limits,
		Auth:          authService,
		Family:        familyService,
		Devices:       deviceService,
		Sync:          syncService,
		HomeAssistant: haService,
		Verifier:      issuer,
		Authorizer:    authpostgres.NewAccessAuthorizer(db),
		Config: httpapi.Config{
			MaxRequestBodyBytes: cfg.MaxRequestBodyBytes,
			Now:                 time.Now,
		},
	})
	server := platform.NewHTTPServerWithRoutes(cfg, db, businessRoutes)
	server.SchemaReadiness = func(ctx context.Context) error {
		return platform.CheckMigrationSchema(ctx, os.Getenv("MIGRATIONS_DIR"), func(ctx context.Context) ([]platform.MigrationRecord, error) {
			return platform.ReadMigrationSchema(ctx, db)
		})
	}

	doors, err := homeassistant.ParseNightDoors(os.Getenv("MOMO_HA_NIGHT_DOORS"))
	if err != nil {
		return err
	}
	monitor := homeassistant.EventMonitor{
		Service: haDomainService,
		Store:   haEvents,
		Client:  haClient,
		Doors:   doors,
	}
	monitorCtx, stopMonitor := context.WithCancel(ctx)
	cleanupDone := make(chan struct{})
	go func() {
		defer close(cleanupDone)
		limits.RunCleanup(monitorCtx)
	}()
	monitorDone := make(chan struct{})
	go func() {
		defer close(monitorDone)
		monitor.Run(monitorCtx)
	}()
	catalogDone := make(chan struct{})
	go func() {
		defer close(catalogDone)
		haDomainService.RunCatalogMonitor(monitorCtx, haRepositories.Integrations)
	}()
	defer func() {
		stopMonitor()
		<-catalogDone
		<-monitorDone
		<-cleanupDone
	}()

	fmt.Printf("momo-backend %s listening on %s\n", cfg.AppVersion, cfg.HTTPAddr)
	return serveHTTP(ctx, server.HTTPServer, httpShutdownTimeout)
}

func migrate(ctx context.Context) error {
	cfg, err := platform.LoadConfig()
	if err != nil {
		return fmt.Errorf("load config: %w", err)
	}
	directory := os.Getenv("MIGRATIONS_DIR")
	if err := (platform.SQLMigrationRunner{DatabaseURL: cfg.DatabaseURL, Directory: directory}).Run(ctx); err != nil {
		return fmt.Errorf("migrate: %w", err)
	}
	return nil
}

func healthcheck(ctx context.Context) error {
	cfg, err := platform.LoadConfigReadOnly()
	if err != nil {
		return err
	}
	host, port, err := net.SplitHostPort(cfg.HTTPAddr)
	if err != nil {
		return err
	}
	if host == "" || host == "0.0.0.0" || host == "::" {
		host = "127.0.0.1"
	}
	url := "http://" + net.JoinHostPort(host, port) + "/api/v1/health"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	client := http.Client{}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("health endpoint returned %s", resp.Status)
	}
	return nil
}

func revokeSessions(ctx context.Context, args []string) error {
	all := len(args) == 1 && args[0] == "--all"
	if !all && !(len(args) == 2 && args[0] == "--user" && processing.UUID(args[1])) {
		return errors.New("usage: momo-backend revoke-sessions --user UUID | --all")
	}
	cfg, err := platform.LoadConfigReadOnly()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, databaseStartupTimeout)
	defer cancel()
	db, err := platform.OpenPostgresSQL(cfg.DatabaseURL)
	if err != nil {
		return errors.New("cannot open database for session revocation")
	}
	defer db.Close()
	repo := authpostgres.NewRefreshTokenRepository(db)
	if all {
		err = repo.RevokeAll(ctx)
	} else {
		err = repo.RevokeUser(ctx, args[1])
	}
	if err != nil {
		return errors.New("session revocation failed")
	}
	fmt.Println("Session revocation completed.")
	return nil
}

func schemaCheck(ctx context.Context) error {
	cfg, err := platform.LoadConfigReadOnly()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, databaseStartupTimeout)
	defer cancel()
	db, err := platform.OpenPostgresSQL(cfg.DatabaseURL)
	if err != nil {
		return errors.New("schema-check: could not open database")
	}
	defer db.Close()
	if err := platform.CheckMigrationSchema(ctx, os.Getenv("MIGRATIONS_DIR"), func(ctx context.Context) ([]platform.MigrationRecord, error) {
		return platform.ReadMigrationSchema(ctx, db)
	}); err != nil {
		return errors.New("schema-check: migration ledger does not match this image or could not be read; no changes were made")
	}
	fmt.Println("Schema check passed (read-only migration identity check; not restore/history validation).")
	return nil
}

func (s *attributedHomeAssistantService) Fusion(ctx context.Context, actor homeassistant.Actor, id string) (homeassistant.FusionView, error) {
	return s.service.Fusion(contextWithHomeAssistantActor(ctx, actor), actor, id)
}

func (s *attributedHomeAssistantService) SetFloorAccess(ctx context.Context, actor homeassistant.Actor, id string, grant homeassistant.FloorGrant) error {
	return s.service.SetFloorAccess(contextWithHomeAssistantActor(ctx, actor), actor, id, grant)
}
