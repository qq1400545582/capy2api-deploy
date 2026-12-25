package server

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"time"
)

// Monthly quota persistence for named API keys.
//
// The counters live in memory on keyState and are flushed to
// <data_dir>/key_quota.json a few seconds after they change, plus once on
// shutdown. Entries are keyed by the SHA-256 of the secret so renaming a key
// keeps its usage while rotating the secret starts a fresh budget.

type quotaRecord struct {
	Month   string  `json:"month"`
	Tokens  int64   `json:"tokens"`
	CostUSD float64 `json:"cost_usd"`
}

type quotaFile struct {
	Keys map[string]quotaRecord `json:"keys"`
}

// SetQuotaPersistPath enables persistence at path and loads any saved counters.
// An empty path disables persistence.
func (g *keyGate) SetQuotaPersistPath(path string) {
	if g == nil {
		return
	}
	g.mu.Lock()
	g.quotaPath = path
	g.mu.Unlock()
	if path != "" {
		g.loadQuota()
	}
}

func (g *keyGate) markDirty() {
	if g != nil {
		g.dirty.Store(true)
	}
}

func (g *keyGate) loadQuota() {
	g.mu.RLock()
	path := g.quotaPath
	g.mu.RUnlock()
	if path == "" {
		return
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return
	}
	var f quotaFile
	if err := json.Unmarshal(raw, &f); err != nil {
		log.Printf("key quota: ignoring unreadable %s: %v", path, err)
		return
	}
	g.mu.RLock()
	defer g.mu.RUnlock()
	for hashHex, rec := range f.Keys {
		b, err := hex.DecodeString(hashHex)
		if err != nil || len(b) != 32 {
			continue
		}
		var h [32]byte
		copy(h[:], b)
		st := g.byHash[h]
		if st == nil {
			continue
		}
		st.mu.Lock()
		if st.month == "" || rec.Month > st.month {
			st.month = rec.Month
			st.usedTokens = rec.Tokens
			st.usedCost = rec.CostUSD
		}
		st.mu.Unlock()
	}
}

func (g *keyGate) persistQuota() error {
	g.quotaMu.Lock()
	defer g.quotaMu.Unlock()
	g.mu.RLock()
	path := g.quotaPath
	states := append([]*keyState(nil), g.states...)
	g.mu.RUnlock()
	if path == "" {
		return nil
	}
	f := quotaFile{Keys: map[string]quotaRecord{}}
	now := time.Now()
	for _, st := range states {
		st.mu.Lock()
		st.rollMonthLocked(now)
		if st.usedTokens != 0 || st.usedCost != 0 {
			h := sha256.Sum256([]byte(st.spec.Key))
			f.Keys[hex.EncodeToString(h[:])] = quotaRecord{
				Month:   st.month,
				Tokens:  st.usedTokens,
				CostUSD: st.usedCost,
			}
		}
		st.mu.Unlock()
	}
	b, err := json.MarshalIndent(f, "", "  ")
	if err != nil {
		return err
	}
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".key-quota-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := func() {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
	}
	if err := tmp.Chmod(0o600); err != nil {
		cleanup()
		return err
	}
	if _, err := tmp.Write(b); err != nil {
		cleanup()
		return err
	}
	if err := tmp.Sync(); err != nil {
		cleanup()
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}

// RunQuotaPersister flushes dirty quota counters periodically and once when
// ctx is cancelled. It returns immediately when persistence is disabled.
func (g *keyGate) RunQuotaPersister(ctx context.Context) {
	if g == nil {
		return
	}
	g.mu.RLock()
	enabled := g.quotaPath != ""
	g.mu.RUnlock()
	if !enabled {
		return
	}
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			if g.dirty.Load() {
				_ = g.persistQuota()
			}
			return
		case <-t.C:
			if g.dirty.Swap(false) {
				if err := g.persistQuota(); err != nil {
					g.dirty.Store(true)
					log.Printf("key quota: persist failed: %v", err)
				}
			}
		}
	}
}
