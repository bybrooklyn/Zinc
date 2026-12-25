import { t } from "../i18n.js";
import { head } from "../parts/head.js";

export function render(state, lang = "en") {
  return `${head(state, "wishlist", lang)}<main><button id="wishlistToBasket">${t("wishlist.all_to_basket", lang)}</button></main>`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
