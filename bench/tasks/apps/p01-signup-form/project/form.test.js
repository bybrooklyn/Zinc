import { test } from "node:test";
import assert from "node:assert/strict";
import { makeForm } from "./form.js";

const memory = () => {
  const m = new Map();
  return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) };
};

test("the first step needs a name and an email", () => {
  const f = makeForm({ storage: memory(), send: async () => {} });
  assert.equal(f.next(), false);
  assert.deepEqual(Object.keys(f.state().errors), ["name", "email"]);
  f.input("name", "Sam");
  f.input("email", "sam@example.com");
  assert.equal(f.next(), true);
  assert.equal(f.state().step, 1);
});

test("a full run sends what was typed", async () => {
  let got;
  const f = makeForm({ storage: memory(), send: async (v) => (got = v) });
  f.input("name", "Sam");
  f.input("email", "sam@example.com");
  f.next();
  f.input("days", ["sat"]);
  f.next();
  f.input("message", "hi");
  assert.equal(await f.submit(), true);
  assert.equal(got.name, "Sam");
  assert.deepEqual(got.days, ["sat"]);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
