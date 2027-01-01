import test from "node:test";
import assert from "node:assert";
import { makeSearch } from "./search.js";

test("results arrive", async () => {
  let last;
  const s = makeSearch({ fetchBooks: async () => [{ title: "A", author: "B" }], show: (x) => (last = x) });
  await s.type("a");
  assert.equal(last.status, "done");
  assert.equal(last.results.length, 1);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
