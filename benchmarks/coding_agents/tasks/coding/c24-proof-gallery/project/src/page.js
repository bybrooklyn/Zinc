export const PAGE = `<!doctype html>
<meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>proofs</title>
<style>
  body { font: 15px system-ui, sans-serif; margin: 1.5rem; background: #111; color: #eee }
  #grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(14rem, 1fr)); gap: .6rem }
  figure { margin: 0 } img { width: 100% ; aspect-ratio: 3/2; object-fit: cover }
  button[aria-pressed="true"] { background: #fc6 }
  a { color: #9cf }
</style>
<h1 id="title">Your proofs</h1>
<p><a href="/bundle.tar">Download everything</a></p>
<div id="grid"></div>
<script type="module">
  const api = async (u, o) => (await fetch(u, o)).json();
  const [list, fav] = [await api("/api/list"), await api("/api/favourites")];
  const grid = document.getElementById("grid");
  for (const p of list.pictures) {
    const f = document.createElement("figure");
    const img = document.createElement("img"); img.loading = "lazy"; img.alt = p.name;
    img.src = "/photo?name=" + encodeURIComponent(p.name);
    const b = document.createElement("button"); b.textContent = p.name;
    b.setAttribute("aria-pressed", fav.includes(p.name));
    b.onclick = async () => {
      const now = await api("/api/favourites?name=" + encodeURIComponent(p.name), { method: "POST", headers: { "X-Proof": "1" } });
      b.setAttribute("aria-pressed", now.includes(p.name));
    };
    f.append(img, b); grid.append(f);
  }
</script>`;
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
