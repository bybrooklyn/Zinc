import { createGame } from './game.js';

export function serialize(g) {
  return JSON.stringify({
    version: 1,
    map: g.map,
    seed: g.dice.seed,
    player: g.player,
    crates: g.crates,
    moths: g.moths,
    turn: g.turn,
  });
}

export function deserialize(text) {
  const s = JSON.parse(text);
  if (s.version !== 1) throw new Error('unknown save version ' + s.version);
  const g = createGame(s.map, s.seed);
  g.player = s.player;
  g.crates = s.crates;
  g.moths = s.moths;
  g.turn = s.turn;
  return g;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
