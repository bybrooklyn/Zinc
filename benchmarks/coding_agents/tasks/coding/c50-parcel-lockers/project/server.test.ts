import { test, expect } from "bun:test";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { start } from "./server.ts";

test("a parcel can be put in and looked up", async () => {
  const server = start({ port: 18291, dir: mkdtempSync(join(tmpdir(), "lockers-")) });
  try {
    const made = await fetch(`${server.url}parcels`, { method: "POST", body: JSON.stringify({ locker: "A3", name: "Sam" }) });
    expect(made.status).toBe(201);
    const id = ((await made.json()) as { id: number }).id;
    const back = await (await fetch(`${server.url}parcels/${id}`)).json();
    expect(back).toMatchObject({ locker: "A3", name: "Sam", waiting: true });
  } finally {
    server.stop(true);
  }
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
