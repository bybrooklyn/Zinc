import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "sale", lang)}<main><p class="in-basket-now">${state.basket.lines.filter((l) => l.product.sale).length}</p></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
