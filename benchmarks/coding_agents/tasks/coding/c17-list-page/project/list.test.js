import assert from 'node:assert/strict';
import test from 'node:test';
import { start, update, view } from './list.js';

const run = (...actions) => actions.reduce(update, start);

test('add, tick and remove', () => {
  let s = run({ type: 'add', text: ' milk ' }, { type: 'add', text: 'bread' }, { type: 'add', text: ' ' });
  assert.deepEqual(s.items.map((i) => i.text), ['milk', 'bread']);
  s = update(s, { type: 'toggle', id: s.items[1].id });
  assert.match(view(s), /class="done"/);
  s = update(s, { type: 'remove', id: s.items[0].id });
  assert.equal(s.items.length, 1);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
