#!/usr/bin/env node
import { races } from './src/load.js';

const [command] = process.argv.slice(2);

if (command === 'races') {
  const list = races().map((r) => ({ date: r.date, race: r.race, distance: r.distance, finishers: r.rows.filter((x) => x.place).length }));
  if (process.argv.includes('--json')) console.log(JSON.stringify(list));
  else for (const r of list) console.log(`${r.date}  ${r.race.padEnd(10)} ${r.distance.padEnd(4)} ${r.finishers}`);
} else {
  console.error('usage: node cli.js races [--json]');
  process.exit(2);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
