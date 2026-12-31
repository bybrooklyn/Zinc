import { t } from "../i18n.js";
import { basketIsEmpty, basketTotal } from "../basket/index.js";
import { money } from "../money.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "basket", lang)}<main>${basketIsEmpty(state.basket) ? `<p>${t("basket.empty", lang)}</p>` : `<ul class="basket-lines">${state.basket.lines.map((l) => `<li>${l.count} ${l.product.name}</li>`).join("")}</ul><p class="basket-total">${t("basket.total", lang)}: ${money(basketTotal(state.basket))}</p>`}</main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
