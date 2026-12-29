import { t } from "../i18n.js";
import { basketButton } from "./basket-button.js";

export const head = (state, area, lang) => `<header><h1>${t(`${area}.title`, lang)}</h1>${basketButton(state, lang)}</header>`;
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
