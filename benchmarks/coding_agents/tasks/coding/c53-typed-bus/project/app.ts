import { Bus } from "./bus.ts";
import type { Events } from "./events.ts";

/** Keeps the numbers that hang on the wall. */
export function board(bus: Bus<Events>) {
  const open = new Set<string>();
  const waiting: string[] = [];
  let minutes = 0;
  let closed = false;

  bus.on("job:added", (job) => {
    open.add(job.jobId);
  });
  bus.on("job:done", (job) => {
    open.delete(job.jobId);
    minutes += job.minutes;
  });
  bus.on("part:missing", (m) => {
    waiting.push(`${m.id}: ${m.part}`);
  });
  bus.once("shop:closed", () => {
    closed = true;
  });

  return () => ({ open: [...open], waiting, minutes, closed });
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
