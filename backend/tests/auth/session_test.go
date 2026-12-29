package auth_test

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/momobox/backend/internal/auth"
)

type comparisonCounter struct {
	testHasher
	calls int
}

func (h *comparisonCounter) Compare(hash, password string) error {
	h.calls++
	return h.testHasher.Compare(hash, password)
}

func TestLoginUsesOnePasswordComparisonForBothFailures(t *testing.T) {
	counter := &comparisonCounter{}
	service, err := auth.NewService(existingUsers(), &refreshRepo{}, nil, nil, counter,
		&recordingIssuer{}, &testRandom{}, &testIDs{}, testClock{now: time.Now()}, auth.ServiceConfig{})
	if err != nil {
		t.Fatal(err)
	}
	for i, email := range []string{"missing@example.com", "u@example.com"} {
		_, err := service.Login(context.Background(), auth.LoginRequest{Email: email, Password: "login comparison only"})
		var failure *auth.ServiceError
		if !errors.As(err, &failure) || failure.Code != auth.CodeInvalidCredentials || counter.calls != i+1 {
			t.Fatalf("expected uniform failed login, calls=%d err=%v", counter.calls, err)
		}
	}
}

func TestSessionClaimRoundTrip(t *testing.T) {
	now := time.Unix(1000, 0)
	issuer := auth.HMACJWTIssuer{Secret: []byte("fixture-only-session-roundtrip-key")}
	c := auth.AccessTokenClaims{UserID: "user", SessionID: "session", IssuedAt: now, ExpiresAt: now.Add(time.Minute)}
	token, err := issuer.Issue(c)
	if err != nil {
		t.Fatal(err)
	}
	got, err := issuer.Verify(token, now)
	if err != nil || got.SessionID != c.SessionID {
		t.Fatalf("session identity lost: %v", err)
	}
}
