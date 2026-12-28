import { at, tile } from './board.js';

export function draw(g) {
  let out = '';
  g.board.rows.forEach((row, y) => {
    for (let x = 0; x < row.length; x++) {
      const p = [x, y];
      if (g.player[0] === x && g.player[1] === y) out += '@';
      else if (at(g.crates, p) >= 0) out += at(g.board.marks, p) >= 0 ? '*' : '$';
      else if (at(g.moths, p) >= 0) out += 'm';
      else if (at(g.board.marks, p) >= 0) out += '.';
      else out += tile(g.board, p);
    }
    out += '\n';
  });
  return out;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
