import { readFileSync, writeFileSync, existsSync } from "node:fs";

export function fileRepo(path) {
  return {
    load: () => (existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : []),
    store: (items) => writeFileSync(path, JSON.stringify(items)),
  };
}

export function memoryRepo(items = []) {
  let disk = JSON.stringify(items);
  return {
    load: () => JSON.parse(disk),
    store: (next) => (disk = JSON.stringify(next)),
  };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
