export const DIRS = { n: [0, -1], e: [1, 0], s: [0, 1], w: [-1, 0] };

export function parse(text) {
  const rows = text.replace(/\r/g, '').split('\n').filter((l) => l.length);
  const board = { rows: [], marks: [], player: null, crates: [], moths: [] };
  rows.forEach((line, y) => {
    let floor = '';
    [...line].forEach((c, x) => {
      if (c === '@') board.player = [x, y];
      if (c === '$' || c === '*') board.crates.push([x, y]);
      if (c === 'm') board.moths.push([x, y]);
      if (c === '.' || c === '*') board.marks.push([x, y]);
      floor += c === '#' || c === '~' ? c : ' ';
    });
    board.rows.push(floor);
  });
  if (!board.player) throw new Error('the map has no player');
  return board;
}

export const tile = (board, [x, y]) => board.rows[y]?.[x] ?? '#';
export const at = (list, [x, y]) => list.findIndex((p) => p[0] === x && p[1] === y);
export const add = ([x, y], [dx, dy]) => [x + dx, y + dy];
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
