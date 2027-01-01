/** The summer reading prize: one of the names, all with the same chance. */
export function pick<T>(names: T[]): T {
  if (names.length === 0) throw new Error("nobody took part");
  return names[Math.floor(Math.random() * names.length)];
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
