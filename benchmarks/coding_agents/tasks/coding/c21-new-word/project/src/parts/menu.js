import { t } from "../i18n.js";
import { AREAS } from "./areas.js";

export const menu = (lang) => `<nav>${AREAS.map((a) => `<a href="/${a}">${t(`${a}.title`, lang)}</a>`).join("")}</nav>`;
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
