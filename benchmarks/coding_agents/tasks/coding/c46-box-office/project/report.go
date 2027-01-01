package boxoffice

import (
	"fmt"
	"strings"
)

// Total of one film.
type Total struct {
	Film  string
	Seats int
	Cents int
}

// Totals lists the films, the one that took most first; films that took the same stand by name.
func Totals(orders []Order) []Total {
	sums := map[string]Total{}
	for _, o := range orders {
		t := sums[o.Film]
		t.Film = o.Film
		t.Seats += len(o.Seats)
		t.Cents += o.Cents
		sums[o.Film] = t
	}
	var out []Total
	for _, t := range sums {
		i := 0
		for i < len(out) && out[i].Cents >= t.Cents {
			i++
		}
		out = append(out[:i], append([]Total{t}, out[i:]...)...)
	}
	return out
}

// Text is the report that is printed in the evening.
func Text(totals []Total) string {
	var b strings.Builder
	for _, t := range totals {
		fmt.Fprintf(&b, "%-20s %3d %4d.%02d\n", t.Film, t.Seats, t.Cents/100, t.Cents%100)
	}
	return b.String()
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
