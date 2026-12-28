import { readdir, stat, realpath } from "node:fs/promises";
import { join, resolve, sep, extname } from "node:path";

export const PICTURES = new Set([".jpg", ".jpeg", ".png", ".webp", ".tif", ".tiff", ".gif", ".dng", ".cr3", ".nef", ".arw"]);

export function safeName(name) {
  if (!name || name.includes("\0") || name.includes("/") || name.includes("\\")) return null;
  if (name === "." || name === "..") return null;
  return name;
}

export async function inside(folder, name) {
  const top = await realpath(folder);
  const full = await realpath(join(folder, name));
  if (full !== top && !full.startsWith(top + sep)) throw Object.assign(new Error("outside"), { code: "ENOENT" });
  return full;
}

export function isPicture(name) {
  return PICTURES.has(extname(name).toLowerCase());
}

/** What the client sees in the grid. */
export async function listPictures(folder) {
  const out = [];
  for (const d of await readdir(folder, { withFileTypes: true })) {
    if (d.name.startsWith(".") || !isPicture(d.name)) continue;
    let st;
    try {
      st = await stat(await inside(folder, d.name));
    } catch {
      continue;
    }
    if (st.isFile()) out.push({ name: d.name, size: st.size, mtime: Math.round(st.mtimeMs) });
  }
  out.sort((a, b) => a.name.localeCompare(b.name, "en", { numeric: true }));
  return out;
}

/** Everything that goes into the download: pictures, and whatever else I put there for them (a contract, a readme). */
export async function listForBundle(folder) {
  const out = [];
  for (const d of await readdir(folder, { withFileTypes: true })) {
    if (d.name === ".favourites.json") continue;
    let full;
    try {
      full = await inside(folder, d.name);
      if (!(await stat(full)).isFile()) continue;
    } catch {
      continue;
    }
    out.push({ name: d.name, full });
  }
  return out.sort((a, b) => a.name.localeCompare(b.name));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
