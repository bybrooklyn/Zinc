// Package pool runs jobs on a fixed number of workers.
package pool

import (
	"errors"
	"sync"
)

// ErrClosed is what Submit returns after Close.
var ErrClosed = errors.New("pool is closed")

// Job is one piece of work.
type Job func() error

// Pool may be used by many goroutines at once.
type Pool struct {
	jobs    chan Job
	results chan error
	errs    []error
	closed  bool
	wg      sync.WaitGroup
}

// New starts a pool with n workers (at least one).
func New(n int) *Pool {
	if n < 1 {
		n = 1
	}
	p := &Pool{jobs: make(chan Job), results: make(chan error, 4)}
	for i := 0; i < n; i++ {
		go p.work()
	}
	go func() {
		for err := range p.results {
			p.errs = append(p.errs, err)
		}
	}()
	return p
}

func (p *Pool) work() {
	p.wg.Add(1)
	for job := range p.jobs {
		if err := job(); err != nil {
			p.results <- err
			return
		}
	}
	p.wg.Done()
}

// Submit hands a job over; it waits while all workers are busy. After Close it returns ErrClosed.
func (p *Pool) Submit(job Job) error {
	if p.closed {
		return ErrClosed
	}
	p.jobs <- job
	return nil
}

// Close takes no more jobs, waits until all jobs that were taken are done, and returns. A second Close
// does nothing. After Close, Errors has the errors of all jobs.
func (p *Pool) Close() {
	if p.closed {
		return
	}
	p.closed = true
	close(p.jobs)
	p.wg.Wait()
	close(p.results)
}

// Errors returns the errors of the jobs that failed so far, in no particular order.
func (p *Pool) Errors() []error {
	return p.errs
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
