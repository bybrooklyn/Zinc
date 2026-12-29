import { t } from "../i18n.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "share", lang)}<main><a href="/basket?share=${state.basket.lines.map((l) => `${l.product.id}.${l.count}`).join(",")}">${t("share.link", lang)}</a></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
