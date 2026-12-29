import { t } from "../i18n.js";
import { basketTotal } from "../basket/index.js";
import { money } from "../money.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "account", lang)}<main><p>${t("account.saved_basket", lang)}: ${money(basketTotal(state.basket))}</p></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
