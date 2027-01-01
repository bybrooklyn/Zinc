import { test } from "node:test";
import assert from "node:assert/strict";
import { HeatClient, HeatError } from "../lib/client.js";
import { pretendController } from "../lib/pretend.js";

test("one thing at a time works", async () => {
  const c = new HeatClient(pretendController());
  assert.equal(await c.temperature(1), 21);
  await c.setTarget(1, 19.5);
  assert.equal(await c.target(1), 19.5);
  c.close();
});

test("a week goes there and back", async () => {
  const c = new HeatClient(pretendController());
  const week = Array.from({ length: 7 }, (_, i) => ({ up: i, down: 20 + (i % 3) }));
  await c.saveWeek(week);
  assert.deepEqual(await c.readWeek(), week);
  c.close();
});

test("silence is an error", async () => {
  const c = new HeatClient({ write() {}, onData() {}, close() {} }, { timeout: 10 });
  await assert.rejects(c.temperature(0), HeatError);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
