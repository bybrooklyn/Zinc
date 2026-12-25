import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "recent", lang)}<main><ul>${(state.recent ?? []).filter((p) => !state.basket.lines.some((l) => l.product.id === p.id)).map((p) => `<li>${p.name}</li>`).join("")}</ul></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
