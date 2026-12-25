/** The small number beside the basket in the head of a page. */
export function basketBadge(state) {
  const n = state.basket.lines.length;
  return n ? `<span class="basket-badge">${n}</span>` : "";
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
