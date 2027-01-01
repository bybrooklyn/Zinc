import type { Booking } from "./model.ts";

/** Money taken, in cents. */
export function revenue(all: Booking[]): number {
  return all.reduce((sum, b) => sum + (b.amount ?? 0), 0);
}

export function describe(b: Booking): string {
  if (b.state === "paid") return `${b.id}: paid ${b.paidAt}`;
  if (b.state === "cancelled") return `${b.id}: cancelled (${b.reason})`;
  if (b.state === "done") return `${b.id}: done`;
  return `${b.id}: waiting for money`;
}

export function groupBy(items: any[], key: (item: any) => string): any {
  const out: any = {};
  for (const item of items) (out[key(item)] ??= []).push(item);
  return out;
}

export function pick(item: any, keys: string[]): any {
  return Object.fromEntries(keys.map((k) => [k, item[k]]));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
