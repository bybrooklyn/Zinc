import { readFileSync } from "node:fs";

const read = (lang) => JSON.parse(readFileSync(new URL(`../lang/${lang}.json`, import.meta.url), "utf8"));
const texts = { en: read("en"), de: read("de") };

/** The text for a key; a missing one shows itself as [key]. */
export const t = (key, lang = "en") => texts[lang][key] ?? `[${key}]`;
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
