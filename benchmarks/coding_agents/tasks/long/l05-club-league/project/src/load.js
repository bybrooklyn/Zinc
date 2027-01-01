import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const root = new URL('../results/', import.meta.url).pathname;

function cells(line) {
  const out = [];
  for (const m of line.matchAll(/("[^"]*"|[^,]*)(,|$)/g)) {
    out.push(m[1].replace(/^"|"$/g, ''));
    if (!m[2]) break;
  }
  return out;
}

/** Every race: { date, race, distance, rows: [{ place, name, club, category, time }] }. */
export function races(dir = root) {
  return readdirSync(dir).filter((f) => f.endsWith('.csv')).sort().map((file) => {
    const m = file.match(/^(\d{4}-\d\d-\d\d)-(.+)-([^-]+)\.csv$/);
    const [head, ...lines] = readFileSync(join(dir, file), 'utf8').trim().split('\n');
    const keys = head.split(',');
    return { date: m[1], race: m[2], distance: m[3], rows: lines.map((l) => Object.fromEntries(cells(l).map((v, i) => [keys[i], v]))) };
  });
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
