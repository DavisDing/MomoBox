package httpapi

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/momobox/backend/internal/platform"
)

// A zero peer limit means the route uses verified account/device budgets.
type ratePolicy struct {
	action string
	peer   int
	user   int
}

var limitedRoutes = map[string]ratePolicy{
	"/api/v1/auth/login":                                              {"login", 40, 10},
	"/api/v1/auth/register":                                           {"register", 20, 5},
	"/api/v1/auth/refresh":                                            {"refresh", 180, 30},
	"/api/v1/auth/logout-all":                                         {"logout_all", 0, 5},
	"/api/v1/families/join":                                           {"join", 0, 10},
	"/api/v1/families/invites":                                        {"invite", 0, 10},
	"/api/v1/families/join-requests/review":                           {"join_review", 0, 30},
	"/api/v1/families/members/role":                                   {"member_change", 0, 30},
	"/api/v1/families/members/remove":                                 {"member_change", 0, 30},
	"/api/v1/home-assistant/connection-test":                          {"ha_probe", 0, 20},
	"/api/v1/home-assistant/integrations/{integration_id}/test":       {"ha_probe", 0, 20},
	"/api/v1/home-assistant/integrations/{integration_id}/discover":   {"ha_discover", 0, 20},
	"/api/v1/home-assistant/entities/{entity_id}/commands":            {"ha_command", 0, 120},
	"/api/v1/home-assistant/permission-grants":                        {"ha_grant", 0, 60},
	"/api/v1/home-assistant/permissions":                              {"ha_grant", 0, 60},
	"/api/v1/sync/push":                                               {"push", 0, 240},
}

type policyKey struct{}

// RateLimits is used by every serving process. No forwarded address is
// trusted unless the immediate peer matches an explicitly configured network.
type RateLimits struct {
	db      *sql.DB
	trusted []netip.Prefix
	local   rateLimiter
}

func NewRateLimits(db *sql.DB, proxies string) (*RateLimits, error) {
	if db == nil {
		return nil, errors.New("shared rate limits require PostgreSQL")
	}
	l := &RateLimits{db: db}
	if strings.TrimSpace(proxies) == "" {
		return l, nil
	}
	for _, raw := range strings.Split(proxies, ",") {
		item := strings.TrimSpace(raw)
		prefix, err := netip.ParsePrefix(item)
		if addr, addrErr := netip.ParseAddr(item); addrErr == nil && addr.Zone() == "" {
			addr = addr.Unmap()
			prefix, err = netip.PrefixFrom(addr, addr.BitLen()), nil
		}
		if err != nil || prefix.Bits() == 0 || prefix.Addr().Is4In6() {
			return nil, errors.New("MOMO_TRUSTED_PROXIES requires explicit IP addresses or CIDRs")
		}
		l.trusted = append(l.trusted, prefix.Masked())
	}
	return l, nil
}

func (l *RateLimits) trusts(addr netip.Addr) bool {
	for _, prefix := range l.trusted {
		if prefix.Contains(addr) {
			return true
		}
	}
	return false
}

func (l *RateLimits) peer(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	peer, err := netip.ParseAddr(host)
	if err != nil {
		return "unknown"
	}
	peer = peer.Unmap().WithZone("")
	if !l.trusts(peer) {
		return peer.String()
	}
	chain := strings.Split(strings.Join(r.Header.Values("X-Forwarded-For"), ","), ",")
	if len(chain) > 32 {
		return peer.String()
	}
	for i := len(chain)-1; i >= 0; i-- {
		addr, err := netip.ParseAddr(strings.TrimSpace(chain[i]))
		if err != nil || addr.Zone() != "" {
			return peer.String()
		}
		addr = addr.Unmap()
		if !l.trusts(addr) {
			return addr.String()
		}
	}
	return peer.String()
}

func (l *RateLimits) take(ctx context.Context, key [32]byte, limit int, now time.Time) (int, error) {
	// Tests constructing an isolated router can inject a deterministic clock.
	if l.db == nil {
		return l.local.retryAfter(key, limit, now), nil
	}
	var wait int
	err := l.db.QueryRowContext(ctx, `
INSERT INTO api_rate_windows AS w (bucket, expires_at, hits)
VALUES ($1, statement_timestamp() + interval '1 minute', 1)
ON CONFLICT (bucket) DO UPDATE SET
  hits = CASE WHEN w.expires_at <= statement_timestamp() THEN 1 ELSE least(w.hits + 1, $2::integer + 1) END,
  expires_at = CASE WHEN w.expires_at <= statement_timestamp() THEN excluded.expires_at ELSE w.expires_at END
RETURNING CASE WHEN hits > $2::integer THEN greatest(1, ceil(extract(epoch FROM expires_at - statement_timestamp()))::integer) ELSE 0 END`,
		key[:], limit).Scan(&wait)
	return wait, err
}

// Expiration is checked on every write. Reaping only bounds disk usage.
func (l *RateLimits) Cleanup(ctx context.Context) error {
	_, err := l.db.ExecContext(ctx, `
DELETE FROM api_rate_windows WHERE bucket IN (
    SELECT bucket FROM api_rate_windows WHERE expires_at <= statement_timestamp()
    ORDER BY expires_at LIMIT 4096 FOR UPDATE SKIP LOCKED
) AND expires_at <= statement_timestamp()`)
	return err
}

func (l *RateLimits) RunCleanup(ctx context.Context) {
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for {
		if err := l.Cleanup(ctx); err != nil && ctx.Err() == nil {
			slog.WarnContext(ctx, "rate limit cleanup failed")
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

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
	wait, err := h.limits.take(r.Context(), key, limit, h.cfg.Now())
	if err != nil {
		writeError(w, r, http.StatusServiceUnavailable, "SERVICE_UNAVAILABLE", "rate limit storage unavailable", nil)
		return false
	}
	if wait > 0 {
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
		// Only POST operations consume these budgets. GET /permissions must
		// remain available to verify the outcome of a previous grant.
		if policy, ok := limitedRoutes[pattern]; ok && r.Method == http.MethodPost {
			r = r.WithContext(context.WithValue(r.Context(), policyKey{}, policy))
			if policy.peer > 0 && !h.allow(w, r, "peer", h.limits.peer(r)) {
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

// Bind the refresh budget to persisted identities across token rotations.
func (l *RateLimits) RefreshRetryAfter(ctx context.Context, userID, deviceID string, now time.Time) (int, error) {
	wait, err := l.take(ctx, sha256.Sum256([]byte("user:"+userID)), 90, now)
	if err != nil || wait > 0 || deviceID == "" {
		return wait, err
	}
	return l.take(ctx, sha256.Sum256([]byte("device:"+deviceID)), 30, now)
}

func auditAuthFailure(r *http.Request) {
	if policy, ok := r.Context().Value(policyKey{}).(ratePolicy); ok {
		slog.WarnContext(r.Context(), "authentication rejected", "action", policy.action,
			"request_id", platform.RequestIDFromContext(r.Context()))
	}
}
