// Package fares asks several ticket sellers for a price and takes what comes first.
package fares

import (
	"context"
	"errors"
)

// Source is one seller.
type Source interface {
	Name() string
	// Price gives the price in cents. It gives up when ctx is done.
	Price(ctx context.Context, route string) (int, error)
}

// Quote is a price and who gave it.
type Quote struct {
	Seller string
	Cents  int
}

var ErrNoSources = errors.New("no sellers")
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
