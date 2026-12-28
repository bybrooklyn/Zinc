import { makeSearch } from "./search.js";

const box = document.getElementById("q");
const list = document.getElementById("results");
const status = document.getElementById("status");

async function fetchBooks(q) {
  const r = await fetch("/api/books?q=" + encodeURIComponent(q));
  if (!r.ok) throw new Error(r.statusText);
  return r.json();
}

function show(s) {
  if (s.query === "") box.value = "";
  status.textContent = { idle: "", loading: "Searching...", done: s.results.length + " results", error: "The search failed. Try again." }[s.status];
  list.replaceChildren(
    ...s.results.map((b) => {
      const li = document.createElement("li");
      li.textContent = `${b.title} (${b.author})`;
      return li;
    }),
  );
}

const search = makeSearch({ fetchBooks, show });
box.addEventListener("input", () => search.type(box.value));
box.addEventListener("keydown", (e) => search.key(e.key));
document.getElementById("clear").addEventListener("click", () => search.clear());
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
