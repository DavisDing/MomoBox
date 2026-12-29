package httpapi

import (
	"context"
	"crypto/sha256"
	"log/slog"
	"net"
	"net/http"
	"strconv"
	"sync"
	"time"

	"github.com/momobox/backend/internal/platform"
)

// Limits are per backend process. Only the immediate peer is trusted.
type ratePolicy struct {
	action string
	peer   int
	user   int
}

var limitedRoutes = map[string]ratePolicy{
	"/api/v1/auth/login":                                              {"login", 40, 10},
	"/api/v1/auth/register":                                           {"register", 20, 5},
	"/api/v1/auth/refresh":                                            {"refresh", 180, 30},
	"/api/v1/auth/logout-all":                                         {"logout_all", 20, 5},
	"/api/v1/families/join":                                           {"join", 30, 10},
	"/api/v1/families/invites":                                        {"invite", 30, 10},
	"/api/v1/home-assistant/connection-test":                          {"ha_probe", 60, 20},
	"/api/v1/home-assistant/integrations/{integration_id}/test":       {"ha_probe", 60, 20},
	"/api/v1/home-assistant/integrations/{integration_id}/discover":   {"ha_discover", 60, 20},
	"/api/v1/home-assistant/entities/{entity_id}/commands":            {"ha_command", 360, 120},
	"/api/v1/home-assistant/permission-grants":                        {"ha_grant", 180, 60},
	"/api/v1/sync/push":                                               {"push", 720, 240},
}

type policyKey struct{}
type rateWindow struct {
	until time.Time
	count int
}

type rateLimiter struct {
	mu     sync.Mutex
	nextGC time.Time
	keys   map[[32]byte]rateWindow
}

func (l *rateLimiter) retryAfter(key [32]byte, limit int, now time.Time) int {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.keys == nil {
		l.keys = make(map[[32]byte]rateWindow)
	}
	if !now.Before(l.nextGC) {
		for k, v := range l.keys {
			if !now.Before(v.until) {
				delete(l.keys, k)
			}
		}
		l.nextGC = now.Add(10 * time.Second)
	}
	window, ok := l.keys[key]
	if !ok && len(l.keys) >= 32768 {
		return 10
	}
	if !ok || !now.Before(window.until) {
		window = rateWindow{until: now.Add(time.Minute)}
	}
	if window.count >= limit {
		return int((window.until.Sub(now) + time.Second - 1) / time.Second)
	}
	window.count++
	l.keys[key] = window
	return 0
}

func (h *Handler) allow(w http.ResponseWriter, r *http.Request, dimension, value string) bool {
	p, ok := r.Context().Value(policyKey{}).(ratePolicy)
	if !ok || value == "" {
		return true
	}
	limit := p.user
	if dimension == "peer" {
		limit = p.peer
	}
	key := sha256.Sum256([]byte(p.action + "\x00" + dimension + "\x00" + value))
	if wait := h.limits.retryAfter(key, limit, h.cfg.Now()); wait > 0 {
		w.Header().Set("Retry-After", strconv.Itoa(wait))
		writeError(w, r, http.StatusTooManyRequests, "RATE_LIMITED", "too many requests; retry later", nil)
		return false
	}
	return true
}

func (h *Handler) withLimits(mux *http.ServeMux) http.Handler {
	next := platform.RouteTemplateHandler(mux)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, pattern := mux.Handler(r)
		if policy, ok := limitedRoutes[pattern]; ok {
			r = r.WithContext(context.WithValue(r.Context(), policyKey{}, policy))
			host, _, err := net.SplitHostPort(r.RemoteAddr)
			if err != nil {
				host = r.RemoteAddr
			}
			if host == "" {
				host = "unknown"
			}
			if !h.allow(w, r, "peer", host) {
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

// Bind the refresh budget to persisted identities across token rotations.
func NewRefreshLimit() func(string, string, time.Time) int {
	var limits rateLimiter
	return func(userID, deviceID string, now time.Time) int {
		if wait := limits.retryAfter(sha256.Sum256([]byte("user:"+userID)), 90, now); wait > 0 {
			return wait
		}
		if deviceID != "" {
			return limits.retryAfter(sha256.Sum256([]byte("device:"+deviceID)), 30, now)
		}
		return 0
	}
}

func auditAuthFailure(r *http.Request) {
	if policy, ok := r.Context().Value(policyKey{}).(ratePolicy); ok {
		slog.WarnContext(r.Context(), "authentication rejected", "action", policy.action,
			"request_id", platform.RequestIDFromContext(r.Context()))
	}
}
