import { t } from "../i18n.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "search", lang)}<main><form action="/search"><input name="q"></form><p>${state.basket.lines.some((l) => l.product.name === state.query) ? t("search.in_basket", lang) : ""}</p></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
