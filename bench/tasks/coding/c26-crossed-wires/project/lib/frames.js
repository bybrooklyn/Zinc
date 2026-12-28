export const CMD = { TEMP: 0x10, TARGET: 0x11, SET_TARGET: 0x12, DAY: 0x20, SET_DAY: 0x21 };

export const frame = (cmd, a = 0, b = 0) => Uint8Array.of(0x5a, cmd, a, b);

export function parse(bytes) {
  if (bytes.length !== 4 || bytes[0] !== 0xa5) return null;
  return { cmd: bytes[1], x: bytes[2], y: bytes[3] };
}

// degrees travel as half degrees
export const toWire = (deg) => Math.round(deg * 2);
export const fromWire = (v) => v / 2;
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
