---
name: go
description: Go 1.22 to 1.27 code, go.mod and the newer standard library. Use before writing or fixing .go files.
---
# Go

The `go` line in go.mod decides what compiles. Read it first. Do not raise it unless asked.

## 1. What older habits get wrong

```go
package main

import (
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"slices"
	"strings"
	"sync"
)

func main() {
	var wg sync.WaitGroup
	got := make([]int, 3)
	for i := range 3 { // range over an int, 1.22
		// loop variables are new each turn (1.22): no `i := i` needed
		wg.Go(func() { got[i] = i }) // 1.25; before: Add(1), go, defer Done()
	}
	wg.Wait()
	fmt.Println(slices.Contains(got, 2), min(3, 1, 2)) // 1.21

	m := map[string]int{"b": 2, "a": 1}
	for _, k := range slices.Sorted(maps.Keys(m)) { // 1.23
		fmt.Print(k)
	}
	for part := range strings.SplitSeq("x,y", ",") { // 1.24
		fmt.Print(part)
	}

	err := fmt.Errorf("open: %w", &fs.PathError{Op: "open", Path: "p", Err: fs.ErrNotExist})
	fmt.Println(errors.Is(err, fs.ErrNotExist)) // not err == fs.ErrNotExist
	if pe, ok := errors.AsType[*fs.PathError](err); ok { // 1.26
		fmt.Println(pe.Path)
	}
	p := new(42) // 1.26: a pointer to a value
	fmt.Println(*p)
}
```

## 2. Iterators, generic methods, JSON

```go
package main

import (
	"encoding/json"
	"fmt"
	"iter"
	"time"
)

type List struct{ v []int }

func (l List) All() iter.Seq[int] { // 1.23: usable in `for x := range l.All()`
	return func(yield func(int) bool) {
		for _, x := range l.v {
			if !yield(x) { // stop when the caller breaks
				return
			}
		}
	}
}

func (l List) Map[T any](f func(int) T) []T { // 1.27: methods may have type parameters
	var out []T
	for x := range l.All() {
		out = append(out, f(x))
	}
	return out
}

type E struct {
	At time.Time `json:"at,omitzero"` // 1.24: omitempty never drops a struct
}

func main() {
	fmt.Println(List{[]int{1}}.Map(func(x int) string { return "n" }))
	b, err := json.Marshal(E{})
	fmt.Println(string(b), err)
}
```

## 3. Tests

```go test
package s

import (
	"context"
	"testing"
)

func use(ctx context.Context) error { return ctx.Err() }

func TestUse(t *testing.T) {
	for _, c := range []struct{ name string }{{"a"}, {"b"}} {
		t.Run(c.name, func(t *testing.T) {
			if err := use(t.Context()); err != nil { // 1.24: cancelled when the test ends
				t.Fatal(err)
			}
		})
	}
}

func BenchmarkUse(b *testing.B) {
	for b.Loop() { // 1.24; not for i := 0; i < b.N; i++
		_ = use(context.Background())
	}
}
```

## 4. Rules that save a second try

- An unused import or local is a compile error.
- A write to a nil map panics: `make` it first. `append` returns the new slice: assign it.
- Check every error; wrap with `%w` and say what was being done.
- A goroutine needs a way to end (context or closed channel). Only the sender closes a channel.
- `math/rand/v2` for new code; `os.ReadFile`, not `ioutil`.

## 5. Build, test, read

- `go build ./...`, `go vet ./...`, `go test ./pkg -run 'TestName' -count=1`, add `-race` for goroutines, `gofmt -l .`
- `go mod tidy` after adding an import of a new module.
- Fix the first error first; `go build` stops after ten.
