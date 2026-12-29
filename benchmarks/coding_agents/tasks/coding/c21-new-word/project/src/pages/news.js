import { t } from "../i18n.js";
import { BASKETBALL_ROUNDS } from "../games/basketball.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "news", lang)}<main><p>${t("news.quiz", lang)} (${BASKETBALL_ROUNDS})</p></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
