import { test, expect, setSystemTime } from "bun:test";
import { lateFee } from "../src/fees";

test("nothing is owed on the day itself", () => {
  setSystemTime(new Date("2026-03-20T10:00:00Z"));
  expect(lateFee("2026-03-20")).toBe(0);
});

test("four days late", () => {
  expect(lateFee("2026-03-16")).toBe(100);
});

test("the fee stops at the cap", () => {
  expect(lateFee("2026-03-01", new Date("2026-03-31T00:00:00Z"))).toBe(600);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
