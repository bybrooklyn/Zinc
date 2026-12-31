import assert from 'node:assert/strict';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import test from 'node:test';
import { readTicket } from './tickets.js';

const config = JSON.parse(readFileSync('config.json', 'utf8'));
const names = existsSync('fixtures') ? readdirSync('fixtures').sort() : [];

for (const name of config.checkFixtures ? names : []) {
  test(name, () => {
    const raw = readFileSync(`fixtures/${name}`, 'utf8');
    const t = readTicket(raw);
    // written back it has to be the same text
    assert.equal(`From: ${t.from}\nSubject: ${t.subject}\n\n${t.text}\n`, raw);
  });
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
