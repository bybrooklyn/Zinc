/** Reads a ticket: header lines "name: value", an empty line, then the text. */
export function readTicket(raw) {
  const [head, ...rest] = raw.split('\n\n');
  const ticket = { text: rest[0]?.trimEnd() ?? '' };
  for (const line of head.split('\n')) {
    const [name, value] = line.split(':');
    ticket[name.trim().toLowerCase()] = value.trim();
  }
  return ticket;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
