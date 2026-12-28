// Race times as written by the timing people: "59:10", or "1:02:03" for the slow and the long.

export function parseTime(text) {
  const [m, s] = text.split(':').map(Number);
  return m * 60 + s;
}

export function formatTime(seconds) {
  const h = Math.floor(seconds / 3600), m = Math.floor(seconds / 60) % 60, s = seconds % 60;
  const two = (n) => String(n).padStart(2, '0');
  return h ? `${h}:${two(m)}:${two(s)}` : `${m}:${two(s)}`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
