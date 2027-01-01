import { test, expect, mock } from "bun:test";
import { coverUrl } from "../src/covers";

test("asks once for each book", async () => {
  const fake = mock(async () => new Response(JSON.stringify({ url: "/c/1.jpg" })));
  globalThis.fetch = fake as unknown as typeof fetch;
  expect(await coverUrl("http://covers", "111")).toBe("/c/1.jpg");
  expect(await coverUrl("http://covers", "111")).toBe("/c/1.jpg");
  expect(fake).toHaveBeenCalledTimes(1);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
