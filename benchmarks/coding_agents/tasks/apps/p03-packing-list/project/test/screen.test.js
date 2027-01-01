import { test } from "node:test";
import assert from "node:assert/strict";
import { createScreen } from "../src/screen.js";
import { memoryRepo } from "../src/repo.js";

test("add and tick", () => {
  const s = createScreen({ repo: memoryRepo() });
  s.dispatch({ type: "draft", text: " socks " });
  s.dispatch({ type: "add" });
  s.dispatch({ type: "toggle", row: 0 });
  assert.deepEqual(s.state().rows, [{ id: 1, name: "socks", packed: true }]);
  assert.equal(s.state().draft, "");
});

test("remove says so", () => {
  const s = createScreen({ repo: memoryRepo([{ id: 1, name: "tent", packed: false }]) });
  s.dispatch({ type: "remove", row: 0 });
  assert.equal(s.state().message.text, "Removed tent");
  s.dispatch({ type: "undo" });
  assert.equal(s.state().rows.length, 1);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
