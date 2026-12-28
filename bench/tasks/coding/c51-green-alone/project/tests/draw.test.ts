import { test, expect, spyOn } from "bun:test";
import { pick } from "../src/draw";

test("the draw can reach the first and the last name", () => {
  const dice = spyOn(Math, "random");
  dice.mockReturnValue(0);
  expect(pick(["a", "b", "c"])).toBe("a");
  dice.mockReturnValue(0.999);
  expect(pick(["a", "b", "c"])).toBe("c");
});

test("nobody, no prize", () => {
  expect(() => pick([])).toThrow();
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
