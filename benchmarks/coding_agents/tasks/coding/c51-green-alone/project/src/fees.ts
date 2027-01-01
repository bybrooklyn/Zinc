// money in cents
export const PER_DAY = 25;
export const CAP = 600;

export function daysLate(due: string, back: Date = new Date()): number {
  const d = new Date(due + "T00:00:00Z");
  const days = back.getUTCDate() - d.getUTCDate();
  return Math.max(0, days);
}

export function lateFee(due: string, back?: Date): number {
  return Math.min(CAP, daysLate(due, back) * PER_DAY);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
