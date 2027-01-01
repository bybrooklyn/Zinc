const clock = () => new Date().toTimeString().slice(0, 8);

export function note(what, detail, who) {
  console.log(`  ${clock()}  ${String(what).padEnd(9)} ${detail}${who ? `   (${who})` : ""}`);
}

export function human(n) {
  const units = ["B", "KB", "MB", "GB"];
  let i = 0;
  while (n >= 1000 && i < units.length - 1) {
    n /= 1000;
    i++;
  }
  return i ? `${n.toFixed(1)} ${units[i]}` : `${n} B`;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
