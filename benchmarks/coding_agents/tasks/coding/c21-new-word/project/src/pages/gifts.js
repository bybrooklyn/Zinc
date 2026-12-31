import { t } from "../i18n.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "gifts", lang)}<main><p>${t("gifts.intro", lang)}</p><img src="/img/wicker-basket.jpg" alt=""></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
