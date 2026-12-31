import { t } from "../i18n.js";
import { basketTotal } from "../basket/index.js";
import { head } from "../parts/head.js";

const FREE_FROM_BASKET_TOTAL = 5000;

export function render(state, lang = "en") {
  return `${head(state, "delivery", lang)}<main><p>${basketTotal(state.basket) >= FREE_FROM_BASKET_TOTAL ? t("delivery.free", lang) : "4.90"}</p></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
