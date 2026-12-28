package boxoffice

// Show is one screening with its free seats, in the order of the room.
type Show struct {
	Free []string
}

// Hold takes the first n free seats for a caller who has not paid yet. The show keeps the rest.
func (s *Show) Hold(n int) []string {
	if n > len(s.Free) {
		n = len(s.Free)
	}
	held := s.Free[:n]
	s.Free = s.Free[n:]
	return held
}

// Preview says what the seats would be with the extra ones added, without changing the show.
func (s *Show) Preview(extra ...string) []string {
	return append(s.Free, extra...)
}

// Release gives held seats back, at the end.
func (s *Show) Release(seats []string) {
	s.Free = append(s.Free, seats...)
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
