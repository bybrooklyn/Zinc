import { resolve } from "node:path";
import { statSync } from "node:fs";
import { newToken } from "./auth.js";
import { createShare } from "./server.js";
import { note } from "./log.js";

function parse(argv) {
  const o = { folder: null, port: 0, write: false, publicUrl: null };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--port") o.port = Number(argv[++i]);
    else if (a === "--write" || a === "-w") o.write = true;
    else if (a === "--public-url") o.publicUrl = argv[++i];
    else if (a.startsWith("-")) fail("unknown option " + a);
    else if (o.folder) fail("one folder at a time");
    else o.folder = a;
  }
  if (!o.folder) fail("which folder?");
  if (!Number.isInteger(o.port) || o.port < 0 || o.port > 65535) fail("bad port");
  return o;
}

function fail(msg) {
  console.error("proofshare: " + msg);
  process.exit(1);
}

const opts = parse(process.argv.slice(2));
const folder = resolve(opts.folder);
try {
  if (!statSync(folder).isDirectory()) fail(folder + " is not a folder");
} catch {
  fail("no folder at " + folder);
}
const token = newToken();
const server = createShare({ folder, token, write: opts.write, publicUrl: opts.publicUrl });
server.listen(opts.port, "127.0.0.1", () => {
  const port = server.address().port;
  const base = opts.publicUrl ? opts.publicUrl.replace(/\/$/, "") : `http://localhost:${port}`;
  note("sharing", folder);
  console.log(`  Link:  ${base}/?key=${token}`);
  console.log(`  Port:  ${port}`);
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
