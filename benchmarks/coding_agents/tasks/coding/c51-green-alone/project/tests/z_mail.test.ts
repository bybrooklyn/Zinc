import { test, expect } from "bun:test";
import { send, outbox } from "../src/notify";

test("a mail has its address on top", () => {
  send("c@example.org", "hello");
  expect(outbox.at(-1)).toStartWith("To: c@example.org\n");
});

test("no address, no mail", () => {
  expect(() => send("nobody", "x")).toThrow();
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
