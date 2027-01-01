import { test, expect } from "bun:test";
import { open, take, search } from "./stock";

test("taking some out", () => {
  const db = open(":memory:");
  db.run("INSERT INTO items VALUES ('T1', 'teapot', 5, 900, NULL)");
  expect(take(db, "T1", 2)).toBe(3);
  expect(() => take(db, "T1", 9)).toThrow("not enough");
});

test("search by a part of the name", () => {
  const db = open(":memory:");
  db.run("INSERT INTO items VALUES ('T1', 'teapot', 5, 900, NULL)");
  expect(search(db, "pot").map((i) => i.sku)).toEqual(["T1"]);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
