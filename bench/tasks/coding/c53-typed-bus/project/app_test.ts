import { Bus } from "./bus.ts";
import type { Events } from "./events.ts";
import { board } from "./app.ts";

Deno.test("a new job is on the board", () => {
  const bus = new Bus<Events>();
  const read = board(bus);
  bus.emit("job:added", { jobId: "J1", bench: 2, minutes: 30 });
  if (read().open.join() !== "J1") throw new Error("not on the board");
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
