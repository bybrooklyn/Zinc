// just enough of ustar for what people's unpackers accept
import { createReadStream } from "node:fs";
import { stat } from "node:fs/promises";
import { once } from "node:events";

const octal = (n, width) => n.toString(8).padStart(width - 1, "0") + "\0";

export function header(name, size, mtime) {
  const h = Buffer.alloc(512);
  let prefix = "";
  if (Buffer.byteLength(name) > 100) {
    const cut = name.lastIndexOf("/");
    prefix = name.slice(0, cut);
    name = name.slice(cut + 1);
  }
  h.write(name, 0, 100);
  h.write(octal(0o644, 8), 100);
  h.write(octal(0, 8), 108);
  h.write(octal(0, 8), 116);
  h.write(octal(size, 12), 124);
  h.write(octal(Math.floor(mtime / 1000), 12), 136);
  h.fill(" ", 148, 156);
  h.write("0", 156);
  h.write("ustar\0" + "00", 257);
  h.write(prefix, 345, 155);
  let sum = 0;
  for (const b of h) sum += b;
  h.write(sum.toString(8).padStart(6, "0") + "\0 ", 148);
  return h;
}

export async function writeTar(out, top, entries) {
  const push = async (chunk) => {
    if (!out.write(chunk)) await once(out, "drain");
  };
  for (const e of entries) {
    const st = await stat(e.full);
    await push(header(`${top}/${e.name}`, st.size, st.mtimeMs));
    let sent = 0;
    for await (const chunk of createReadStream(e.full, { end: Math.max(st.size - 1, 0) })) {
      const part = chunk.subarray(0, st.size - sent);
      sent += part.length;
      await push(part);
    }
    if (st.size % 512) await push(Buffer.alloc(512 - (st.size % 512)));
  }
  out.end(Buffer.alloc(1024));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
