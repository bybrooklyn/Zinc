import { t } from "../i18n.js";
import { BASKET_LIMIT } from "../basket/index.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "help", lang)}<main><p>${t("help.limit", lang)} ${BASKET_LIMIT}</p></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
