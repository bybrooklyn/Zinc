import { t } from "../i18n.js";
import { basketTotal, basketIsEmpty } from "../basket/index.js";
import { money } from "../money.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "checkout", lang)}<main>${basketIsEmpty(state.basket) ? `<a href="/basket">${t("basket.empty", lang)}</a>` : `<b>${money(basketTotal(state.basket))}</b>`}</main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
