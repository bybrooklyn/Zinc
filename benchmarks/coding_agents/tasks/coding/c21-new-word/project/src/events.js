const heard = new Map();

/** on("basket:changed", f): f is called with the basket each time. */
export function on(name, f) {
  heard.set(name, [...(heard.get(name) ?? []), f]);
}

export function emit(name, what) {
  for (const f of heard.get(name) ?? []) f(what);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
