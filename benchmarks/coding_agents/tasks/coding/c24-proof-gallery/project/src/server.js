import { createServer } from "node:http";
import { createReadStream, createWriteStream } from "node:fs";
import { stat, rename, unlink } from "node:fs/promises";
import { basename, join, extname } from "node:path";
import { pipeline } from "node:stream/promises";
import { authorized, sessionCookie } from "./auth.js";
import { inside, listForBundle, listPictures, safeName, isPicture } from "./files.js";
import * as favourites from "./favourites.js";
import { writeTar } from "./tar.js";
import { note, human } from "./log.js";
import { PAGE } from "./page.js";

const TYPES = { ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png", ".webp": "image/webp", ".gif": "image/gif" };

function reply(res, code, body, type = "application/json", extra = {}) {
  const data = typeof body === "string" || Buffer.isBuffer(body) ? body : JSON.stringify(body);
  res.writeHead(code, { "Content-Type": type, "Content-Length": Buffer.byteLength(data), "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", ...extra });
  res.end(data);
}

export function createShare({ folder, token, write = false, publicUrl = null }) {
  async function upload(req, res, name) {
    const part = join(folder, name + ".part");
    try {
      await pipeline(req, createWriteStream(part));
    } catch (e) {
      note("upload", `${name} broke off: ${e.code || e.message}`);
      return;
    }
    await rename(part, join(folder, name));
    note("upload", `${name} (${human((await stat(join(folder, name))).size)})`);
    reply(res, 200, { ok: true });
  }

  async function handle(req, res) {
    const url = new URL(req.url, "http://x");
    const who = req.socket.remoteAddress;
    if (!authorized(req, url, token)) return reply(res, 401, "<p>This link does not open anything.</p>", "text/html; charset=utf-8");
    if (url.searchParams.has("key") && url.pathname === "/") {
      note("opened", "the link", who);
      res.writeHead(303, { "Set-Cookie": sessionCookie(token, { publicUrl }), Location: "/" });
      return res.end();
    }
    if (req.method !== "GET" && req.method !== "HEAD" && req.headers["x-proof"] !== "1") return reply(res, 403, { error: "missing header" });
    const route = `${req.method} ${url.pathname}`;
    const name = safeName(url.searchParams.get("name"));
    switch (route) {
      case "GET /":
        return reply(res, 200, PAGE, "text/html; charset=utf-8");
      case "GET /api/list":
        return reply(res, 200, { pictures: await listPictures(folder) });
      case "GET /api/favourites":
        return reply(res, 200, await favourites.read(folder));
      case "POST /api/favourites":
        if (!name || !isPicture(name)) return reply(res, 400, { error: "which picture?" });
        return reply(res, 200, await favourites.toggle(folder, name));
      case "GET /photo": {
        if (!name) return reply(res, 400, { error: "which picture?" });
        const full = await inside(folder, name);
        res.writeHead(200, { "Content-Type": TYPES[extname(name).toLowerCase()] || "application/octet-stream", "Content-Length": (await stat(full)).size });
        return pipeline(createReadStream(full), res);
      }
      case "GET /bundle.tar": {
        const entries = await listForBundle(folder);
        note("bundle", `${entries.length} files`, who);
        res.writeHead(200, { "Content-Type": "application/x-tar", "Content-Disposition": `attachment; filename="${basename(folder)}.tar"` });
        return writeTar(res, basename(folder), entries);
      }
      case "PUT /api/upload":
        if (!write) return reply(res, 403, { error: "read-only" });
        if (!name) return reply(res, 400, { error: "bad name" });
        return upload(req, res, name);
      case "DELETE /api/delete":
        if (!write) return reply(res, 403, { error: "read-only" });
        if (!name) return reply(res, 400, { error: "bad name" });
        await unlink(await inside(folder, name));
        return reply(res, 200, { ok: true });
      default:
        return reply(res, 404, { error: "not found" });
    }
  }

  return createServer((req, res) => {
    handle(req, res).catch((e) => {
      if (res.headersSent) return res.destroy();
      if (e.code === "ENOENT") return reply(res, 404, { error: "not found" });
      note("error", e.message);
      reply(res, 500, { error: "that did not work" });
    });
  });
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
