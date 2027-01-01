// Our own dice, so that a seed means the same everywhere.
export function dice(seed) {
  let s = seed >>> 0;
  return {
    seed: seed >>> 0,
    roll(sides) {
      s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
      return (s >>> 16) % sides;
    },
  };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
