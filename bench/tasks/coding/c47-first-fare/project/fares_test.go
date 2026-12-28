package fares

import (
	"context"
	"testing"
	"time"
)

type fixed struct {
	name  string
	cents int
}

func (f fixed) Name() string                              { return f.name }
func (f fixed) Price(context.Context, string) (int, error) { return f.cents, nil }

func TestFirst(t *testing.T) {
	q, err := First(context.Background(), []Source{fixed{"a", 5}}, "x", time.Second)
	if err != nil || q.Cents != 5 {
		t.Fatal(q, err)
	}
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
