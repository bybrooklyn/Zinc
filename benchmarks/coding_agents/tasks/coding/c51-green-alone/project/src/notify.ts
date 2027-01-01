// Mail goes into this list; a cron job picks it up and really sends it.
export const outbox: string[] = [];

export function send(to: string, text: string): void {
  if (!to.includes("@")) throw new Error("not an address: " + to);
  outbox.push(`To: ${to}\n\n${text}`);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
