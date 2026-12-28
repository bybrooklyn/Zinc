// pure helpers over the item list

export function shown(items, filter) {
  if (filter === "todo") return items.filter((i) => !i.packed);
  if (filter === "done") return items.filter((i) => i.packed);
  return items;
}

export function newItem(items, name) {
  return { id: items.length + 1, name, packed: false };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
