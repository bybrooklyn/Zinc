import { t } from "../i18n.js";
import { basketBadge } from "./basket-badge.js";

export const basketButton = (state, lang) =>
  `<a class="basket-button" href="/basket">${t("basket.open", lang)}${basketBadge(state)}</a>`;
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
