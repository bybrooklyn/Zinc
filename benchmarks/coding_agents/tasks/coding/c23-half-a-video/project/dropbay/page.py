# the whole page in one string, so there is nothing to install
HTML = """<!doctype html>
<meta charset="utf-8"><title>dropbay</title>
<style>body{font:16px system-ui;max-width:40em;margin:2em auto}li{list-style:none;padding:.2em}</style>
<h1>Shared folder</h1><ul id="list"></ul><input type="file" id="pick" multiple><div id="status"></div>
<script>
const CHUNK = 8 * 1024 * 1024;
async function load() {
  const r = await fetch("/api/list"); const d = await r.json();
  list.innerHTML = "";
  for (const e of d.entries) {
    const li = document.createElement("li"), a = document.createElement("a");
    a.textContent = e.name + (e.dir ? "/" : "  " + e.human);
    a.href = "/dl?path=" + encodeURIComponent(e.name);
    li.append(a); list.append(li);
  }
}
async function send(file) {
  let offset = 0, overwrite = false, tries = 0;
  for (;;) {
    const end = Math.min(offset + CHUNK, file.size), final = end === file.size;
    const q = new URLSearchParams({path: file.name, offset, size: file.size});
    if (final) q.set("final", 1);
    if (overwrite) q.set("overwrite", 1);
    let r;
    try {
      r = await fetch("/api/upload?" + q, {method: "PUT", headers: {"X-Dropbay": "1"}, body: file.slice(offset, end)});
    } catch (err) {
      if (++tries > 5) throw err;
      await new Promise(ok => setTimeout(ok, 2000 * tries));
      continue;                       // same piece again
    }
    const body = await r.json();
    if (r.status === 409 && body.error === "exists") {
      if (!confirm(file.name + " is there already. Replace it?")) return;
      overwrite = true; offset = 0; continue;
    }
    if (r.status === 409 && body.error === "offset") { offset = body.size; continue; }
    if (!r.ok) throw new Error(body.error);
    tries = 0; offset = end;
    status.textContent = file.name + " " + Math.round(100 * offset / (file.size || 1)) + "%";
    if (final) return;
  }
}
pick.onchange = async () => { for (const f of pick.files) await send(f); load(); };
load();
</script>
"""
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
