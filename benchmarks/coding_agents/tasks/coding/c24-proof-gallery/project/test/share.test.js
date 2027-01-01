import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createShare } from "../src/server.js";
import { safeName, listPictures } from "../src/files.js";
import { header } from "../src/tar.js";

async function share(opts = {}) {
  const folder = await mkdtemp(join(tmpdir(), "p-"));
  await writeFile(join(folder, "IMG_2.jpg"), "two");
  await writeFile(join(folder, "IMG_10.jpg"), "ten!");
  const server = createShare({ folder, token: "t0k", ...opts });
  await new Promise((ok) => server.listen(0, "127.0.0.1", ok));
  const base = `http://127.0.0.1:${server.address().port}`;
  return { folder, server, base };
}

test("the list is in the order a person counts", async () => {
  const s = await share();
  assert.deepEqual((await listPictures(s.folder)).map((p) => p.name), ["IMG_2.jpg", "IMG_10.jpg"]);
  s.server.close();
});

test("no key, no pictures", async () => {
  const s = await share();
  assert.equal((await fetch(s.base + "/api/list")).status, 401);
  const r = await fetch(s.base + "/api/list", { headers: { authorization: "Bearer t0k" } });
  assert.equal(r.status, 200);
  s.server.close();
});

test("names with slashes are refused", () => {
  assert.equal(safeName("../x"), null);
  assert.equal(safeName("a.jpg"), "a.jpg");
});

test("a tar header is 512 bytes", () => {
  assert.equal(header("x/a", 3, 0).length, 512);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
