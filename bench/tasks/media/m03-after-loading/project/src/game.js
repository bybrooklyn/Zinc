import { DIRS, parse, tile, at, add } from './board.js';
import { dice } from './dice.js';

export function createGame(mapText, seed) {
  const b = parse(mapText);
  return {
    map: mapText,
    board: b,
    player: b.player,
    crates: b.crates,
    moths: b.moths,
    turn: 0,
    dice: dice(seed),
    past: [],
  };
}

const free = (g, p) => tile(g.board, p) !== '#' && at(g.crates, p) < 0 && at(g.moths, p) < 0;

// Where something ends up that enters `to` going in `d`.
function slide(g, to, d) {
  let p = to;
  while (tile(g.board, p) === '~') p = add(p, d);
  return p;
}

function flutter(g) {
  for (let i = 0; i < g.moths.length; i++) {
    const d = Object.values(DIRS)[g.dice.roll(4)];
    const to = add(g.moths[i], d);
    if (free(g, to) && !(to[0] === g.player[0] && to[1] === g.player[1])) g.moths[i] = to;
  }
}

/** One turn. Returns false when the move is not possible. */
export function step(g, dir) {
  const d = DIRS[dir];
  if (!d) return false;
  const to = add(g.player, d);
  if (tile(g.board, to) === '#' || at(g.moths, to) >= 0) return false;
  const crate = at(g.crates, to);
  if (crate >= 0 && !free(g, add(to, d))) return false;

  g.past.push({ player: g.player, crates: g.crates, moths: g.moths, turn: g.turn });
  if (crate >= 0) g.crates[crate] = slide(g, add(to, d), d);
  // a pushed crate leaves the square to us
  g.player = slide(g, to, d);
  flutter(g);
  g.turn += 1;
  return true;
}

export function undo(g) {
  const before = g.past.pop();
  if (!before) return false;
  Object.assign(g, before);
  return true;
}

export const solved = (g) => g.board.marks.every((m) => at(g.crates, m) >= 0);

/** What a player sees. */
export function view(g) {
  return {
    player: [...g.player],
    crates: g.crates.map((p) => [...p]),
    moths: g.moths.map((p) => [...p]),
    turn: g.turn,
    solved: solved(g),
  };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
