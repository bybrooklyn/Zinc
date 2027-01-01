import { test, expect } from "bun:test";

test("the cover service answers locally", async () => {
  const server = Bun.serve({ port: 0, fetch: () => new Response("pong") });
  try {
    expect(await (await fetch(server.url)).text()).toBe("pong");
  } finally {
    server.stop(true);
  }
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
