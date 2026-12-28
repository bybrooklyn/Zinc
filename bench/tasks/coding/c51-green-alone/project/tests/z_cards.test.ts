import { test, expect } from "bun:test";
import { cardNumber } from "../src/ids";

test("card numbers have ten digits and differ", () => {
  const a = cardNumber();
  const b = cardNumber();
  expect(a).toMatch(/^\d{10}$/);
  expect(a).not.toBe(b);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
