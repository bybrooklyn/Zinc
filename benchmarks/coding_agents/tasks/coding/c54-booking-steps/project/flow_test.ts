import { request, pay, finish } from "./flow.ts";
import { revenue, groupBy, pick } from "./report.ts";

Deno.test("a paid booking counts", () => {
  const b = finish(pay(request("B1", "blue", 2), "2026-05-02"));
  if (revenue([b]) !== 2400) throw new Error("revenue");
});

Deno.test("grouping and picking", () => {
  const g = groupBy([request("B1", "blue", 1), request("B2", "green", 1)], (b) => b.room);
  if (g.blue.length !== 1) throw new Error("group");
  if (JSON.stringify(pick({ a: 1, b: 2 }, ["a"])) !== '{"a":1}') throw new Error("pick");
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
