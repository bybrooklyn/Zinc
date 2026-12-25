import { t } from "../i18n.js";
import { MAX_PER_BASKET_LINE } from "../basket/index.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "product", lang)}<main><form class="add-to-basket"><input name="count" max="${MAX_PER_BASKET_LINE}"><button>${t("product.add_to_basket", lang)}</button></form></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
