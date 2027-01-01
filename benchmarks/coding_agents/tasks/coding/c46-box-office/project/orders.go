// Package boxoffice takes the orders of a small cinema.
package boxoffice

import (
	"fmt"
	"strconv"
	"strings"
	"time"
)

// Order is one line of the export: date;film;seats;cents
type Order struct {
	Day   time.Time
	Film  string
	Seats []string
	Cents int
}

// LineError says which line of an import could not be read.
type LineError struct {
	Line int
	Why  string
}

func (e *LineError) Error() string { return fmt.Sprintf("line %d: %s", e.Line, e.Why) }

func check(o Order, line int) *LineError {
	if o.Film == "" {
		return &LineError{line, "no film"}
	}
	if len(o.Seats) == 0 {
		return &LineError{line, "no seats"}
	}
	return nil
}

func parse(text string, line int) (Order, error) {
	var o Order
	f := strings.Split(text, ";")
	if len(f) != 4 {
		return o, &LineError{line, "expected 4 fields"}
	}
	day, err := time.Parse("2006-02-01", f[0])
	if err != nil {
		return o, &LineError{line, "bad date"}
	}
	o.Day = day
	o.Film = strings.TrimSpace(f[1])
	o.Seats = strings.Fields(f[2])
	if f[3] != "" {
		cents, err := strconv.Atoi(f[3])
		if err != nil {
			err = &LineError{line, "bad price"}
		}
		o.Cents = cents
	}
	return o, err
}

// Import reads all lines. It stops at the first bad one.
func Import(text string) ([]Order, error) {
	var orders []Order
	for i, l := range strings.Split(text, "\n") {
		if strings.TrimSpace(l) == "" {
			continue
		}
		o, err := parse(l, i+1)
		if err != nil {
			return nil, err
		}
		var bad error = check(o, i+1)
		if bad != nil {
			return nil, bad
		}
		orders = append(orders, o)
	}
	return orders, nil
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
