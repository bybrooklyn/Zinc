package pool

import (
	"errors"
	"sync/atomic"
	"testing"
)

func TestJobsRun(t *testing.T) {
	p := New(4)
	var n atomic.Int64
	for i := 0; i < 100; i++ {
		if err := p.Submit(func() error { n.Add(1); return nil }); err != nil {
			t.Fatal(err)
		}
	}
	p.Close()
	if n.Load() != 100 {
		t.Fatalf("%d jobs ran", n.Load())
	}
}

func TestOneError(t *testing.T) {
	p := New(2)
	p.Submit(func() error { return errors.New("bad") })
	p.Submit(func() error { return nil })
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
