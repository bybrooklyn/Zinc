export interface Events {
  "job:added": { jobId: string; bench: number; minutes: number };
  "job:finished": { jobId: string; minutes: number };
  "part:missing": { jobId: string; part: string };
  "shop:closed": void;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
