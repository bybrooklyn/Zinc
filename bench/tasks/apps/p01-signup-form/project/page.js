import { makeForm } from "./form.js";
import { render } from "./render.js";

const root = document.getElementById("form");

async function send(values) {
  const r = await fetch("/api/volunteers", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(values) });
  if (!r.ok) throw new Error(r.statusText);
}

const form = makeForm({ storage: localStorage, send, show: (s) => (root.innerHTML = render(s)) });
root.innerHTML = render(form.state());

// typing does not redraw, or the cursor would jump
root.addEventListener("input", (e) => {
  const t = e.target;
  if (t.name === "days") form.input("days", [...root.querySelectorAll("[name=days]:checked")].map((x) => x.value));
  else form.input(t.name, t.type === "checkbox" ? t.checked : t.value);
});

root.addEventListener("click", (e) => {
  const what = e.target.dataset.do;
  if (what) form[what]();
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
