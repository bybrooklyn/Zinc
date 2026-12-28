import { readFile, writeFile, rename } from "node:fs/promises";
import { join } from "node:path";

const FILE = ".favourites.json";
let chain = Promise.resolve();

export async function read(folder) {
  try {
    const v = JSON.parse(await readFile(join(folder, FILE), "utf8"));
    return Array.isArray(v) ? v : [];
  } catch (e) {
    if (e.code === "ENOENT") return [];
    throw e;
  }
}

export function toggle(folder, name) {
  const next = chain.then(async () => {
    const now = new Set(await read(folder));
    now.has(name) ? now.delete(name) : now.add(name);
    const tmp = join(folder, FILE + ".tmp");
    await writeFile(tmp, JSON.stringify([...now].sort()));
    await rename(tmp, join(folder, FILE));
    return [...now].sort();
  });
  chain = next.catch(() => {});
  return next;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
