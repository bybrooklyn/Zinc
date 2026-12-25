import { basketTotal } from "../basket/index.js";
import { money } from "../money.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "print", lang)}<main><pre class="basket-print">${state.basket.lines.map((l) => `${l.count} x ${l.product.name}`).join("\n")}\n${money(basketTotal(state.basket))}</pre></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
