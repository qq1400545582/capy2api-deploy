package server

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"fmt"
	"math"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"capy2api/internal/config"
	"capy2api/internal/upstream"
)

// keyIdentity is the authenticated caller for one request.
type keyIdentity struct {
	name   string
	scope  string          // stable key namespace for sessions/responses
	models map[string]bool // nil = all models allowed
	state  *keyState       // nil for legacy/open identities (no limits)
}

// keyScope derives a stable namespace from the secret key material rather than
// its display name: renaming a key must not orphan sticky sessions or stored
// response mappings, and two keys can never collide.
func keyScope(key string) string {
	sum := sha256.Sum256([]byte(key))
	const scopeHexLen = 16
	return "key-" + fmt.Sprintf("%x", sum[:scopeHexLen])
}

func (id *keyIdentity) allowsModel(model string) bool {
	if id == nil || len(id.models) == 0 {
		return true
	}
	if id.models[model] {
		return true
	}
	// Provider wildcard entries such as "deepseek/*".
	if i := strings.LastIndex(model, "/"); i > 0 && id.models[model[:i]+"/*"] {
		return true
	}
	return false
}

type keyCtxKey struct{}

func identityFrom(ctx context.Context) *keyIdentity {
	id, _ := ctx.Value(keyCtxKey{}).(*keyIdentity)
	return id
}

// keyState is the mutable limiter state for one named key.
type keyState struct {
	spec    config.APIKeySpec
	scope   string
	expires time.Time // zero = never expires

	mu         sync.Mutex
	tokens     float64
	lastRefill time.Time
	inFlight   int
	accepted   uint64
	rejected   uint64

	// Monthly quota counters. month is the "2006-01" bucket they belong to;
	// crossing into a new month resets both counters lazily under mu.
	month         string
	usedTokens    int64
	usedCost      float64
	quotaRejected uint64
}

// rollMonthLocked resets the monthly counters when the calendar month changed.
func (st *keyState) rollMonthLocked(now time.Time) {
	m := now.Format("2006-01")
	if st.month != m {
		st.month = m
		st.usedTokens = 0
		st.usedCost = 0
	}
}

func (st *keyState) expiredLocked(now time.Time) bool {
	return !st.expires.IsZero() && !now.Before(st.expires)
}

func (st *keyState) quotaExhaustedLocked() bool {
	if st.spec.MonthlyTokens > 0 && st.usedTokens >= st.spec.MonthlyTokens {
		return true
	}
	if st.spec.MonthlyCostUSD > 0 && st.usedCost >= st.spec.MonthlyCostUSD {
		return true
	}
	return false
}

// blocked reports a non-limit refusal (expiry or monthly quota) for callers
// that only need a yes/no answer, such as the model-list authorize path.
func (st *keyState) blocked(now time.Time) string {
	st.mu.Lock()
	defer st.mu.Unlock()
	st.rollMonthLocked(now)
	if st.expiredLocked(now) {
		return "key_expired"
	}
	if st.quotaExhaustedLocked() {
		return "quota_exceeded"
	}
	return ""
}

// recordUsage adds one completed turn's billed tokens and estimated cost to
// the key's monthly counters.
func (st *keyState) recordUsage(tokens int64, cost float64, now time.Time) {
	if tokens == 0 && cost == 0 {
		return
	}
	st.mu.Lock()
	st.rollMonthLocked(now)
	st.usedTokens += tokens
	st.usedCost += cost
	st.mu.Unlock()
}

// admit applies the per-key expiry, monthly quota, RPM bucket and concurrency
// cap. On refusal it returns an OpenAI-style error code and a Retry-After hint
// in seconds.
func (st *keyState) admit(now time.Time) (ok bool, code string, retryAfter int) {
	st.mu.Lock()
	defer st.mu.Unlock()
	st.rollMonthLocked(now)
	if st.expiredLocked(now) {
		st.rejected++
		return false, "key_expired", 0
	}
	if st.quotaExhaustedLocked() {
		st.rejected++
		st.quotaRejected++
		// Retry hint points at the next calendar-month reset.
		next := time.Date(now.Year(), now.Month()+1, 1, 0, 0, 0, 0, now.Location())
		sec := int(math.Ceil(next.Sub(now).Seconds()))
		if sec < 1 {
			sec = 1
		}
		return false, "quota_exceeded", sec
	}
	if max := st.spec.MaxConcurrent; max > 0 && st.inFlight >= max {
		st.rejected++
		return false, "concurrency_limit_exceeded", 1
	}
	// Check concurrency before spending a rate token so a rejected concurrent
	// request does not silently burn RPM budget.
	if rpm := st.spec.RPM; rpm > 0 {
		if st.lastRefill.IsZero() {
			st.lastRefill = now
			st.tokens = float64(rpm)
		}
		if elapsed := now.Sub(st.lastRefill).Seconds(); elapsed > 0 {
			st.tokens += elapsed * float64(rpm) / 60.0
			if st.tokens > float64(rpm) {
				st.tokens = float64(rpm)
			}
			st.lastRefill = now
		}
		if st.tokens < 1 {
			need := (1 - st.tokens) * 60.0 / float64(rpm)
			st.rejected++
			sec := int(math.Ceil(need))
			if sec < 1 {
				sec = 1
			}
			return false, "rate_limit_exceeded", sec
		}
		st.tokens--
	}
	st.inFlight++
	st.accepted++
	return true, "", 0
}

func (st *keyState) release() {
	st.mu.Lock()
	if st.inFlight > 0 {
		st.inFlight--
	}
	st.mu.Unlock()
}

// keyGate authenticates bearer credentials and enforces per-key limits.
type keyGate struct {
	legacy string

	mu     sync.RWMutex
	states []*keyState
	byHash map[[32]byte]*keyState

	// Quota persistence (optional). See keyquota.go.
	quotaPath string
	quotaMu   sync.Mutex
	dirty     atomic.Bool
}

func newKeyGate(cfg *config.Config) *keyGate {
	g := &keyGate{legacy: cfg.APIKey}
	g.rebuild(cfg.APIKeysSnapshot())
	return g
}

func (g *keyGate) rebuild(specs []config.APIKeySpec) {
	g.mu.Lock()
	defer g.mu.Unlock()
	reuse := make(map[[32]byte]*keyState, len(g.byHash))
	for hash, st := range g.byHash {
		reuse[hash] = st
	}
	states := make([]*keyState, 0, len(specs))
	byHash := make(map[[32]byte]*keyState, len(specs))
	for _, sp := range specs {
		sp.Models = append([]string(nil), sp.Models...)
		exp, _ := config.ParseKeyExpiry(sp.ExpiresAt)
		keyHash := sha256.Sum256([]byte(sp.Key))
		st := reuse[keyHash]
		if st != nil {
			// Preserve in-flight count, RPM bucket and monthly usage across
			// hot reloads; only the limits change.
			st.mu.Lock()
			st.spec = sp
			st.expires = exp
			st.mu.Unlock()
		} else {
			st = &keyState{spec: sp, scope: keyScope(sp.Key), expires: exp}
		}
		states = append(states, st)
		if sp.Key != "" {
			byHash[keyHash] = st
		}
	}
	g.states = states
	g.byHash = byHash
}

func bearerToken(r *http.Request) string {
	auth := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if strings.HasPrefix(auth, prefix) {
		return auth[len(prefix):]
	}
	// Anthropic clients (Claude Code, Anthropic SDKs) authenticate with
	// x-api-key instead of Authorization: Bearer.
	if k := strings.TrimSpace(r.Header.Get("x-api-key")); k != "" {
		return k
	}
	return ""
}

func secureEqual(a, b string) bool {
	ha := sha256.Sum256([]byte(a))
	hb := sha256.Sum256([]byte(b))
	return subtle.ConstantTimeCompare(ha[:], hb[:]) == 1
}

func (g *keyGate) authenticate(r *http.Request) (*keyIdentity, bool) {
	token := bearerToken(r)
	g.mu.RLock()
	defer g.mu.RUnlock()
	// Check the master key first: even if a malformed config somehow carried a
	// named key with the same secret, the master credential must never be
	// shadowed (for example by a disabled named entry).
	if g.legacy != "" && token != "" && secureEqual(token, g.legacy) {
		return &keyIdentity{name: "default", scope: "default"}, true
	}
	if token != "" && len(g.byHash) > 0 {
		if st, ok := g.byHash[sha256.Sum256([]byte(token))]; ok {
			if st.spec.Disabled {
				return nil, false
			}
			scope := st.scope
			if scope == "" {
				scope = keyScope(st.spec.Key)
			}
			return &keyIdentity{name: st.spec.Name, scope: scope, models: toModelSet(st.spec.Models), state: st}, true
		}
	}
	if g.legacy != "" {
		return nil, false
	}
	if len(g.states) > 0 {
		// Named keys are configured and no legacy key exists: an unmatched or
		// empty bearer is rejected rather than treated as open access.
		return nil, false
	}
	// Fail closed: no credentials configured means no one is authenticated.
	return nil, false
}

// isAdmin reports whether the request carries the legacy master key. Named
// API keys may call the inference surface but must never read internal status
// or metrics.
func (g *keyGate) isAdmin(r *http.Request) bool {
	if g == nil || g.legacy == "" {
		return false
	}
	return secureEqual(bearerToken(r), g.legacy)
}

func toModelSet(models []string) map[string]bool {
	if len(models) == 0 {
		return nil
	}
	m := make(map[string]bool, len(models))
	for _, id := range models {
		if id = strings.TrimSpace(id); id != "" {
			m[id] = true
		}
	}
	if len(m) == 0 {
		return nil
	}
	return m
}

// KeyInfo is the status/metrics view of one named key.
type KeyInfo struct {
	Name          string   `json:"name"`
	KeyMasked     string   `json:"key_masked"`
	RPM           int      `json:"rpm,omitempty"`
	MaxConcurrent int      `json:"max_concurrent,omitempty"`
	Models        []string `json:"models,omitempty"`
	Disabled      bool     `json:"disabled,omitempty"`
	MonthlyTokens int64    `json:"monthly_tokens,omitempty"`
	MonthlyCost   float64  `json:"monthly_cost_usd,omitempty"`
	ExpiresAt     string   `json:"expires_at,omitempty"`
	InFlight      int      `json:"in_flight"`
	Accepted      uint64   `json:"accepted"`
	Rejected      uint64   `json:"rejected"`
	// Monthly usage and derived state.
	Month          string  `json:"month,omitempty"`
	UsedTokens     int64   `json:"used_tokens"`
	UsedCostUSD    float64 `json:"used_cost_usd"`
	QuotaRejected  uint64  `json:"quota_rejected,omitempty"`
	Expired        bool    `json:"expired,omitempty"`
	QuotaExhausted bool    `json:"quota_exhausted,omitempty"`
	// Completed / SuccessRate / AvgDurationMs come from the request recorder
	// (joined by name in statusSnapshot).
	Completed     int64   `json:"completed"`
	SuccessRate   float64 `json:"success_rate"`
	AvgDurationMs float64 `json:"avg_duration_ms"`
}

func maskKey(k string) string {
	if k == "" {
		return ""
	}
	if len(k) <= 8 {
		return "…"
	}
	return k[:4] + "…" + k[len(k)-4:]
}

func (g *keyGate) stats() []KeyInfo {
	g.mu.RLock()
	states := append([]*keyState(nil), g.states...)
	g.mu.RUnlock()
	out := make([]KeyInfo, 0, len(states))
	now := time.Now()
	for _, st := range states {
		st.mu.Lock()
		st.rollMonthLocked(now)
		info := KeyInfo{
			Name:           st.spec.Name,
			KeyMasked:      maskKey(st.spec.Key),
			RPM:            st.spec.RPM,
			MaxConcurrent:  st.spec.MaxConcurrent,
			Models:         append([]string(nil), st.spec.Models...),
			Disabled:       st.spec.Disabled,
			MonthlyTokens:  st.spec.MonthlyTokens,
			MonthlyCost:    st.spec.MonthlyCostUSD,
			ExpiresAt:      st.spec.ExpiresAt,
			InFlight:       st.inFlight,
			Accepted:       st.accepted,
			Rejected:       st.rejected,
			Month:          st.month,
			UsedTokens:     st.usedTokens,
			UsedCostUSD:    st.usedCost,
			QuotaRejected:  st.quotaRejected,
			Expired:        st.expiredLocked(now),
			QuotaExhausted: st.quotaExhaustedLocked(),
		}
		st.mu.Unlock()
		out = append(out, info)
	}
	return out
}

func (g *keyGate) specs() []config.APIKeySpec {
	g.mu.RLock()
	defer g.mu.RUnlock()
	out := make([]config.APIKeySpec, 0, len(g.states))
	for _, st := range g.states {
		sp := st.spec
		sp.Models = append([]string(nil), sp.Models...)
		out = append(out, sp)
	}
	return out
}

// APIKeys returns a copy of the configured named keys (including secrets); the
// panel uses it to preserve a key the operator did not retype.
func (s *Server) APIKeys() []config.APIKeySpec {
	return s.keys.specs()
}

// SetAPIKeys validates and installs a named key list, updating the live gate
// and the in-memory config.
func (s *Server) SetAPIKeys(specs []config.APIKeySpec) error {
	clean, err := config.ValidateAPIKeys(s.keys.legacy, specs)
	if err != nil {
		return err
	}
	s.cfg.SetAPIKeys(clean)
	s.keys.rebuild(clean)
	return nil
}

// lookupModelPrice resolves a model's price: exact id, then provider wildcard
// ("deepseek/*"), then the "default" entry.
func lookupModelPrice(prices map[string]config.ModelPrice, model string) config.ModelPrice {
	if len(prices) == 0 {
		return config.ModelPrice{}
	}
	if p, ok := prices[model]; ok {
		return p
	}
	if i := strings.LastIndex(model, "/"); i > 0 {
		if p, ok := prices[model[:i]+"/*"]; ok {
			return p
		}
	}
	if p, ok := prices["default"]; ok {
		return p
	}
	return config.ModelPrice{}
}

// estimateCostUSD prices one turn's token usage with the configured table.
// Models without a matching entry cost $0, which is correct for the free
// ads-tier models this gateway primarily serves.
func estimateCostUSD(prices map[string]config.ModelPrice, model string, u upstream.Usage) float64 {
	p := lookupModelPrice(prices, model)
	in, out := p.Input, p.Output
	if in < 0 {
		in = 0
	}
	if out < 0 {
		out = 0
	}
	return float64(u.InputTokens)*in/1e6 + float64(u.OutputTokens)*out/1e6
}

// recordKeyUsage charges one turn's tokens (input + output) and estimated cost
// to a named key's monthly counters. Called from turnUsage.add so every
// protocol and every usage source (realtime events, public SSE, backfill)
// funnels through one place. A nil state is the unlimited master key.
func (s *Server) recordKeyUsage(st *keyState, model string, u upstream.Usage) {
	if st == nil {
		return
	}
	tokens := int64(u.InputTokens + u.OutputTokens)
	cost := estimateCostUSD(s.cfg.PricingSnapshot(), model, u)
	if tokens == 0 && cost == 0 {
		return
	}
	st.recordUsage(tokens, cost, time.Now())
	if s.keys != nil {
		s.keys.markDirty()
	}
}
