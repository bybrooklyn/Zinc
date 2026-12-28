package fares

import (
	"context"
	"sync"
	"time"
)

// Cache remembers quotes for a while. Safe to use from many goroutines.
type Cache struct {
	mu      sync.Mutex
	entries map[string]entry
	ttl     time.Duration
	now     func() time.Time
}

type entry struct {
	quote Quote
	until time.Time
}

func NewCache(ttl time.Duration) Cache {
	return Cache{ttl: ttl, now: time.Now}
}

func (c Cache) lookup(route string) (Quote, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	e, ok := c.entries[route]
	if !ok || !c.now().Before(e.until) {
		return Quote{}, false
	}
	return e.quote, true
}

func (c Cache) store(route string, q Quote) {
	if c.entries == nil {
		c.entries = map[string]entry{}
	}
	c.entries[route] = entry{q, c.now().Add(c.ttl)}
}

// Get returns the remembered quote, or asks the sellers and remembers what it got.
func (c Cache) Get(ctx context.Context, sources []Source, route string) (Quote, error) {
	if q, ok := c.lookup(route); ok {
		return q, nil
	}
	q, err := First(ctx, sources, route, 2*time.Second)
	if err != nil {
		return Quote{}, err
	}
	c.store(route, q)
	return q, nil
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
