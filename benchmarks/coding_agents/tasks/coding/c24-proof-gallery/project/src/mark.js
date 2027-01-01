// Watermark for proofs. Unfinished: needs an image library or a PPM path, and I have neither yet.
export function placement(width, height, markW, markH, corner = "se", margin = 0.03) {
  const m = Math.round(Math.min(width, height) * margin);
  const x = corner.endsWith("e") ? width - markW - m : m;
  const y = corner.startsWith("s") ? height - markH - m : m;
  return { x: Math.max(0, x), y: Math.max(0, y) };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
