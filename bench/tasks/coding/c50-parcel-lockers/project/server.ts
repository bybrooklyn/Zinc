import { join } from "node:path";
import { Store, type Parcel } from "./store.ts";

export interface Options {
  port?: number;
  dir: string;
}

const HEALTHY = new Response("ok");

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), { status, headers: { "content-type": "application/json" } });
}

export function start(opts: Options) {
  const store = new Store(join(opts.dir, "parcels.json"));
  const port = opts.port || Number(process.env.PORT) || 8080;

  return Bun.serve({
    port,
    development: false,
    async fetch(req) {
      const url = new URL(req.url);
      if (req.url.endsWith("/health")) return HEALTHY;

      if (req.method === "POST" && url.pathname === "/parcels") {
        const body = (await req.json().catch(() => null)) as Partial<Parcel> | null;
        if (!body || typeof body.locker !== "string" || typeof body.name !== "string") {
          return json({ error: "locker and name are needed" }, 400);
        }
        const parcel = await store.add(body.locker, body.name);
        return json(parcel, 201);
      }

      if (req.method === "GET" && req.url.endsWith("/parcels")) {
        return json(await store.list(url.searchParams.get("locker")));
      }

      if (req.method === "GET" && url.pathname.startsWith("/parcels/")) {
        const found = await store.get(Number(url.pathname.slice("/parcels/".length)));
        return found ? json(found) : json({ error: "no such parcel" }, 404);
      }

      // the printed labels, one text file each
      if (req.method === "GET" && url.pathname.startsWith("/labels/")) {
        const name = decodeURIComponent(url.pathname.slice("/labels/".length));
        return new Response(Bun.file(join(opts.dir, "labels", name)));
      }

      return json({ error: "not found" }, 404);
    },
  });
}

if (import.meta.main) {
  const server = start({ dir: process.env.DATA_DIR || "data" });
  console.log(`lockers on ${server.url}`);
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
