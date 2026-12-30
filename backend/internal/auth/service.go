package auth

import (
	"context"
	"crypto/sha256"
	"errors"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/momobox/backend/internal/family"
)

type ServiceConfig struct {
	RegistrationMode  RegistrationMode
	AccessTokenTTL    time.Duration
	RefreshTokenTTL   time.Duration
	RefreshPepper     []byte
	RefreshRetryAfter func(ctx context.Context, userID, deviceID string, now time.Time) (int, error)
}

type Service struct {
	users       UserRepository
	refresh     RefreshTokenRepository
	memberships MembershipReader
	devices     DeviceReader
	dummyHash   string
	hasher      PasswordHasher
	issuer      AccessTokenIssuer
	random      RandomTokenSource
	ids         IDGenerator
	clock       Clock
	config      ServiceConfig
	refreshHash HMACRefreshTokenHasher
}

func NewService(users UserRepository, refresh RefreshTokenRepository, memberships MembershipReader, devices DeviceReader, hasher PasswordHasher, issuer AccessTokenIssuer, random RandomTokenSource, ids IDGenerator, clock Clock, config ServiceConfig) (*Service, error) {
	if users == nil || refresh == nil || hasher == nil || issuer == nil || random == nil || ids == nil || clock == nil {
		return nil, errors.New("auth service dependencies must not be nil")
	}
	if config.RegistrationMode == "" {
		config.RegistrationMode = RegistrationFirstSetup
	}
	if config.AccessTokenTTL <= 0 {
		config.AccessTokenTTL = 15 * time.Minute
	}
	if config.RefreshTokenTTL <= 0 {
		config.RefreshTokenTTL = 30 * 24 * time.Hour
	}
	// Pay the configured password cost on misses as well as on wrong passwords.
	dummyHash, err := hasher.Hash("login comparison only")
	if err != nil {
		return nil, errors.New("cannot initialize password comparison")
	}
	return &Service{dummyHash: dummyHash, users: users, refresh: refresh, memberships: memberships, devices: devices, hasher: hasher, issuer: issuer, random: random, ids: ids, clock: clock, config: config, refreshHash: HMACRefreshTokenHasher{Pepper: config.RefreshPepper}}, nil
}

func (s *Service) Register(ctx context.Context, request RegisterRequest) (AuthResponse, error) {
	var empty AuthResponse
	if err := validateRegistration(request); err != nil {
		return empty, err
	}
	mode := s.config.RegistrationMode
	count, err := s.users.Count(ctx)
	if err != nil {
		return empty, err
	}
	invited := strings.TrimSpace(request.InviteCode) != ""
	if !invited && (mode == RegistrationInviteOnly || (mode == RegistrationFirstSetup && count > 0)) {
		return empty, newError(CodeRegistrationClosed, "registration is not available")
	}
	if mode != RegistrationFirstSetup && mode != RegistrationOpen && mode != RegistrationInviteOnly {
		return empty, newError(CodeValidation, "unsupported registration mode")
	}
	normalizedEmail := NormalizeEmail(request.Email)
	passwordHash, err := s.hasher.Hash(request.Password)
	if err != nil {
		return empty, withCause(CodeValidation, "password cannot be processed", err)
	}
	userID, err := s.ids.NewID()
	if err != nil {
		return empty, err
	}
	stored := StoredUser{User: User{ID: userID, Email: normalizedEmail, Nickname: strings.TrimSpace(request.Nickname)}, PasswordHash: passwordHash}
	if invited {
		repository, ok := s.memberships.(InvitedRegistration)
		if !ok {
			return empty, newError(CodeRegistrationClosed, "invited registration unavailable")
		}
		pepper := sha256.Sum256(append([]byte("momobox/family-invite/v1\x00"), s.config.RefreshPepper...))
		hash := family.InviteCodeHasher{Pepper: pepper[:]}.Hash(strings.TrimSpace(request.InviteCode))
		response, session, err := s.prepareAuth(stored.User, "", FamilyMembership{})
		if err != nil {
			return empty, err
		}
		if err := repository.CreateInvited(ctx, stored, hash, session); err != nil {
			return empty, err
		}
		return response, nil
	}
	var createErr error
	if mode == RegistrationFirstSetup {
		if repository, ok := s.users.(interface {
			CreateFirst(context.Context, StoredUser) error
		}); ok {
			createErr = repository.CreateFirst(ctx, stored)
		} else {
			createErr = s.users.Create(ctx, stored)
		}
	} else {
		createErr = s.users.Create(ctx, stored)
	}
	if err := createErr; err != nil {
		if hasCode(err, CodeEmailAlreadyExists) {
			return empty, err
		}
		return empty, err
	}
	return s.issueAuth(ctx, stored.User, "", "")
}

func (s *Service) Login(ctx context.Context, request LoginRequest) (AuthResponse, error) {
	var empty AuthResponse
	if strings.TrimSpace(request.Email) == "" || request.Password == "" {
		return empty, newError(CodeValidation, "email and password are required")
	}
	if len(request.Password) > 72 {
		return empty, newError(CodeInvalidCredentials, "email or password is invalid")
	}
	if request.Device != nil {
		if err := validateDevice(*request.Device); err != nil {
			return empty, err
		}
	}
	stored, err := s.users.FindByEmail(ctx, NormalizeEmail(request.Email))
	hash := stored.PasswordHash
	if err != nil {
		hash = s.dummyHash
	}
	if compareErr := s.hasher.Compare(hash, request.Password); err != nil || compareErr != nil {
		return empty, newError(CodeInvalidCredentials, "email or password is invalid")
	}
	scope, _, err := s.currentScope(ctx, stored.ID)
	if err != nil {
		return empty, err
	}
	if request.Device != nil {
		if scope.FamilyID == "" {
			return empty, newError(CodeValidation, "a family must be selected before registering a sync device")
		}
		if s.devices != nil {
			if err := s.devices.UpsertDevice(ctx, DeviceRecord{ID: request.Device.DeviceID, UserID: stored.ID, FamilyID: scope.FamilyID, DeviceName: strings.TrimSpace(request.Device.DeviceName), Platform: request.Device.Platform, AppVersion: strings.TrimSpace(request.Device.AppVersion), CreatedAt: s.clock.Now()}); err != nil {
				return empty, err
			}
		}
	}
	return s.issueAuth(ctx, stored.User, deviceID(request.Device), scope.FamilyID)
}

func (s *Service) Refresh(ctx context.Context, request RefreshRequest) (AuthResponse, error) {
	var empty AuthResponse
	raw := strings.TrimSpace(request.RefreshToken)
	if len(raw) < 32 {
		return empty, newError(CodeInvalidToken, "refresh token is invalid")
	}
	record, err := s.refresh.FindByHash(ctx, s.refreshHash.Hash(raw))
	if err != nil {
		return empty, newError(CodeInvalidToken, "refresh token is invalid")
	}
	now := s.clock.Now()
	if record.RevokedAt != nil {
		return empty, newError(CodeRefreshRevoked, "refresh token has been revoked")
	}
	if !record.ExpiresAt.After(now) {
		return empty, newError(CodeTokenExpired, "refresh token has expired")
	}
	if check := s.config.RefreshRetryAfter; check != nil {
		wait, err := check(ctx, record.UserID, record.DeviceID, now)
		if err != nil {
			return empty, withCause(CodeUnavailable, "rate limit storage unavailable", err)
		}
		if wait > 0 {
			return empty, &ServiceError{Code: CodeRateLimited, Message: "too many requests", RetryAfter: wait}
		}
	}
	stored, err := s.users.FindByID(ctx, record.UserID)
	if err != nil {
		return empty, newError(CodeInvalidToken, "refresh token is invalid")
	}
	newRaw, err := s.random.RandomToken()
	if err != nil {
		return empty, err
	}
	newID, err := s.ids.NewID()
	if err != nil {
		return empty, err
	}
	scope, _, err := s.currentScope(ctx, stored.ID)
	if err != nil {
		return empty, err
	}
	deviceID := record.DeviceID
	if record.FamilyID == "" || record.FamilyID != scope.FamilyID {
		// A sync device is family-scoped. If the user's current family changed
		// after this refresh token was issued, the old device must not be
		// carried into a token for the new family. The client can register or
		// log in with a device again after selecting the new family.
		deviceID = ""
	}
	if request.DeviceID != "" {
		// Registration does not issue tokens. A refresh may bind the session
		// only to an active device owned by this user in the current family.
		if s.devices == nil || scope.FamilyID == "" {
			return empty, newError(CodeInvalidToken, "registered device is unavailable")
		}
		devices, err := s.devices.ListUserDevices(ctx, stored.ID)
		if err != nil {
			return empty, err
		}
		found := false
		for _, device := range devices {
			if device.ID == request.DeviceID && device.RevokedAt == nil {
				found = true
				break
			}
		}
		if !found {
			return empty, newError(CodeInvalidToken, "registered device is unavailable")
		}
		deviceID = request.DeviceID
	}
	newRecord := RefreshTokenRecord{ID: newID, SessionID: record.SessionID, TokenHash: s.refreshHash.Hash(newRaw), UserID: record.UserID, FamilyID: scope.FamilyID, DeviceID: deviceID, CreatedAt: now, ExpiresAt: now.Add(s.config.RefreshTokenTTL)}
	access, err := s.issuer.Issue(AccessTokenClaims{SessionID: record.SessionID, UserID: stored.ID, FamilyID: scope.FamilyID, Role: scope.Role, DeviceID: deviceID, IssuedAt: now, ExpiresAt: now.Add(s.config.AccessTokenTTL)})
	if err != nil {
		return empty, err
	}
	if err := s.refresh.Rotate(ctx, record.TokenHash, newRecord, now); err != nil {
		return empty, err
	}
	return AuthResponse{User: stored.User, AccessToken: access, RefreshToken: newRaw, ExpiresIn: int64(s.config.AccessTokenTTL / time.Second)}, nil
}

func (s *Service) Logout(ctx context.Context, claims AccessTokenClaims, request RefreshRequest) error {
	raw := strings.TrimSpace(request.RefreshToken)
	if len(raw) < 32 {
		return newError(CodeInvalidToken, "refresh token is invalid")
	}
	hash := s.refreshHash.Hash(raw)
	record, err := s.refresh.FindByHash(ctx, hash)
	if err != nil {
		return newError(CodeInvalidToken, "refresh token is invalid")
	}
	if claims.SessionID == "" || record.SessionID != claims.SessionID ||
		record.UserID != claims.UserID || record.DeviceID != claims.DeviceID ||
		(record.DeviceID != "" && record.FamilyID != claims.FamilyID) {
		return newError(CodeInvalidToken, "refresh token is invalid")
	}
	// A concurrent refresh may already have retired this exact token.
	// The verified pair still identifies the same session, never a new login.
	now := s.clock.Now()
	if !record.ExpiresAt.After(now) {
		return newError(CodeTokenExpired, "refresh token has expired")
	}
	return s.refresh.RevokeSession(ctx, claims.UserID, claims.SessionID, now)
}

func (s *Service) LogoutAll(ctx context.Context, claims AccessTokenClaims) error {
	if claims.UserID == "" || claims.SessionID == "" {
		return newError(CodeInvalidToken, "authenticated session required")
	}
	return s.refresh.RevokeUser(ctx, claims.UserID)
}

func (s *Service) CurrentUser(ctx context.Context, accessToken string) (MeResponse, error) {
	var empty MeResponse
	claims, err := s.issuer.Verify(strings.TrimSpace(accessToken), s.clock.Now())
	if err != nil {
		return empty, newError(CodeInvalidToken, "access token is invalid")
	}
	stored, err := s.users.FindByID(ctx, claims.UserID)
	if err != nil {
		return empty, newError(CodeInvalidToken, "access token is invalid")
	}
	response := MeResponse{User: stored.User, Families: []FamilyMembership{}, Devices: []SyncDevice{}}
	if s.memberships != nil {
		response.Families, err = s.memberships.ListUserMemberships(ctx, stored.ID)
		if err != nil {
			return empty, err
		}
	}
	if s.devices != nil {
		response.Devices, err = s.devices.ListUserDevices(ctx, stored.ID)
		if err != nil {
			return empty, err
		}
	}
	return response, nil
}

func (s *Service) issueAuth(ctx context.Context, user User, deviceID, familyID string) (AuthResponse, error) {
	scope, _, err := s.currentScope(ctx, user.ID)
	if err != nil {
		return AuthResponse{}, err
	}
	if familyID != "" && scope.FamilyID != familyID {
		return AuthResponse{}, newError(CodeInvalidToken, "selected family is no longer available")
	}
	response, session, err := s.prepareAuth(user, deviceID, scope)
	if err != nil {
		return AuthResponse{}, err
	}
	if err := s.refresh.Create(ctx, session); err != nil {
		return AuthResponse{}, err
	}
	return response, nil
}

func (s *Service) prepareAuth(user User, deviceID string, scope FamilyMembership) (AuthResponse, RefreshTokenRecord, error) {
	now := s.clock.Now()
	rawRefresh, err := s.random.RandomToken()
	if err != nil {
		return AuthResponse{}, RefreshTokenRecord{}, err
	}
	refreshID, err := s.ids.NewID()
	if err != nil {
		return AuthResponse{}, RefreshTokenRecord{}, err
	}
	access, err := s.issuer.Issue(AccessTokenClaims{
		SessionID: refreshID, UserID: user.ID, FamilyID: scope.FamilyID, Role: scope.Role,
		DeviceID: deviceID, IssuedAt: now, ExpiresAt: now.Add(s.config.AccessTokenTTL),
	})
	if err != nil {
		return AuthResponse{}, RefreshTokenRecord{}, err
	}
	session := RefreshTokenRecord{
		ID: refreshID, SessionID: refreshID, TokenHash: s.refreshHash.Hash(rawRefresh),
		UserID: user.ID, FamilyID: scope.FamilyID, DeviceID: deviceID,
		CreatedAt: now, ExpiresAt: now.Add(s.config.RefreshTokenTTL),
	}
	return AuthResponse{
		User: user, AccessToken: access, RefreshToken: rawRefresh,
		ExpiresIn: int64(s.config.AccessTokenTTL / time.Second),
	}, session, nil
}

func (s *Service) currentScope(ctx context.Context, userID string) (FamilyMembership, bool, error) {
	if s.memberships == nil {
		return FamilyMembership{}, false, nil
	}
	membership, ok, err := s.memberships.CurrentUserMembership(ctx, userID)
	if err != nil {
		return FamilyMembership{}, false, err
	}
	if !ok {
		return FamilyMembership{}, false, nil
	}
	return membership, true, nil
}

func NormalizeEmail(email string) string { return strings.ToLower(strings.TrimSpace(email)) }

func validateRegistration(request RegisterRequest) error {
	if !validEmail(request.Email) {
		return newError(CodeValidation, "email is invalid")
	}
	passwordLength := utf8.RuneCountInString(request.Password)
	if passwordLength < 12 || len(request.Password) > 72 {
		return newError(CodeValidation, "password must be at least 12 characters and at most 72 UTF-8 bytes")
	}
	if n := utf8.RuneCountInString(strings.TrimSpace(request.Nickname)); n < 1 || n > 80 {
		return newError(CodeValidation, "nickname must be 1-80 characters")
	}
	if request.Device != nil {
		return newError(CodeValidation, "device registration is only available after joining a family")
	}
	return nil
}

func validEmail(email string) bool {
	email = NormalizeEmail(email)
	at := strings.LastIndexByte(email, '@')
	return at > 0 && at < len(email)-1 && !strings.ContainsAny(email[at+1:], " @")
}

func validateDevice(device RegisterDeviceRequest) error {
	if strings.TrimSpace(device.DeviceID) == "" || utf8.RuneCountInString(strings.TrimSpace(device.DeviceName)) < 1 || utf8.RuneCountInString(strings.TrimSpace(device.DeviceName)) > 120 {
		return newError(CodeValidation, "device is invalid")
	}
	if device.Platform != "android" && device.Platform != "ios" && device.Platform != "other" {
		return newError(CodeValidation, "device platform is invalid")
	}
	return nil
}

func deviceID(device *RegisterDeviceRequest) string {
	if device == nil {
		return ""
	}
	return strings.TrimSpace(device.DeviceID)
}
