import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "compare", lang)}<main><table>${state.basket.lines.map((basketLine) => `<tr><td>${basketLine.product.name}</td></tr>`).join("")}</table></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
