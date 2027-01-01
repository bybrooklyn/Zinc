package boxoffice

import "testing"

func TestImportOne(t *testing.T) {
	o, err := Import("2026-03-03;Heat;A1 A2;1800\n")
	if err != nil || len(o) != 1 || o[0].Cents != 1800 {
		t.Fatal(o, err)
	}
}

func TestHold(t *testing.T) {
	s := &Show{Free: []string{"A1", "A2", "A3"}}
	if got := s.Hold(2); len(got) != 2 || len(s.Free) != 1 {
		t.Fatal(got, s.Free)
	}
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
