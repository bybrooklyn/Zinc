export const ROOMS = ["hall", "kitchen", "bedroom", "office"];

/** One refresh of the tablet. */
export async function snapshot(client) {
  const rows = await Promise.all(
    ROOMS.map(async (name, i) => ({ name, now: await client.temperature(i), want: await client.target(i) })),
  );
  return rows;
}

export function render(rows) {
  return rows.map((r) => `${r.name.padEnd(8)} ${r.now.toFixed(1)}°  (wants ${r.want.toFixed(1)}°)`).join("\n");
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
