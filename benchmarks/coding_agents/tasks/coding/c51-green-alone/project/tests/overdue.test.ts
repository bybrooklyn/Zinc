import { test, expect, mock } from "bun:test";

const sent: string[] = [];
mock.module("../src/notify", () => ({
  outbox: sent,
  send: (to: string) => void sent.push(to),
}));

const { remind } = await import("../src/overdue");

test("only late books are written about", () => {
  const loans = [
    { title: "Dune", who: "a@example.org", due: "2026-03-01" },
    { title: "Emma", who: "b@example.org", due: "2026-03-09" },
  ];
  expect(remind(loans, new Date("2026-03-05T00:00:00Z"))).toBe(1);
  expect(sent).toEqual(["a@example.org"]);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
