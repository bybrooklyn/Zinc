// a controller that lives in memory, for the tablet view while the real one is unplugged
import { CMD } from "./frames.js";

export function pretendController({ delay = 2 } = {}) {
  const temps = [39, 42, 36, 40];
  const targets = [40, 40, 38, 42];
  const week = Array.from({ length: 7 }, () => ({ up: 6, down: 22 }));
  const held = week.map((d) => ({ ...d }));
  let listener = () => {};
  let open = true;
  const answer = (cmd, x, y) => setTimeout(() => open && listener(Uint8Array.of(0xa5, cmd, x, y)), delay);
  return {
    week,
    targets,
    write([magic, cmd, a, b]) {
      if (magic !== 0x5a || !open) return;
      if (cmd === CMD.TEMP) answer(cmd, a, temps[a]);
      else if (cmd === CMD.TARGET) answer(cmd, a, targets[a]);
      else if (cmd === CMD.SET_TARGET) answer(cmd, a, (targets[a] = b));
      else if (cmd === CMD.DAY) answer(cmd, week[a].up, week[a].down);
      else if (cmd === CMD.SET_DAY) {
        held[a >> 5] = { up: a & 31, down: b };
        if (a >> 5 === 6) held.forEach((d, i) => (week[i] = d));
        answer(cmd, a >> 5, 0);
      }
    },
    onData(f) {
      listener = f;
    },
    close() {
      open = false;
    },
  };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
