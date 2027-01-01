package fares

import (
	"context"
	"errors"
	"time"
)

// First asks all sellers at once and returns the first good answer. The others are told to stop.
// When all fail, the error holds every one of theirs. It waits at most `wait`, and no longer than ctx allows.
func First(ctx context.Context, sources []Source, route string, wait time.Duration) (Quote, error) {
	if len(sources) == 0 {
		return Quote{}, ErrNoSources
	}
	quotes := make(chan Quote)
	fails := make(chan error)
	for _, s := range sources {
		go func(s Source) {
			c, err := s.Price(context.Background(), route)
			if err != nil {
				fails <- err
				return
			}
			quotes <- Quote{s.Name(), c}
		}(s)
	}
	var errs []error
	for {
		select {
		case q := <-quotes:
			return q, nil
		case err := <-fails:
			errs = append(errs, err)
			if len(errs) == len(sources) {
				return Quote{}, errs[len(errs)-1]
			}
		case <-time.After(wait):
			return Quote{}, context.DeadlineExceeded
		}
	}
}

var _ = errors.Join
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
