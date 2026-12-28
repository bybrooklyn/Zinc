import test from 'node:test';
import assert from 'node:assert/strict';
import { createGame, step, view } from '../src/game.js';
import { serialize, deserialize } from '../src/save.js';

const ROOM = '#######\n#@ $ .#\n#     #\n#######\n';

test('pushing a crate onto the mark solves the room', () => {
  const g = createGame(ROOM, 1);
  for (const d of ['e', 'e', 'e']) assert.ok(step(g, d));
  assert.equal(view(g).solved, true);
});

test('a wall is not a move', () => {
  const g = createGame(ROOM, 1);
  assert.equal(step(g, 'n'), false);
  assert.equal(g.turn, 0);
});

test('a save comes back as it was', () => {
  const g = createGame(ROOM, 1);
  step(g, 's');
  assert.deepEqual(view(deserialize(serialize(g))), view(g));
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
