export function makeSearch({ fetchBooks, show }) {
  let state = { query: "", status: "idle", results: [] };
  const set = (patch) => {
    state = { ...state, ...patch };
    show(state);
  };

  return {
    async type(text) {
      set({ query: text, status: "loading" });
      const results = await fetchBooks(text);
      set({ status: "done", results });
    },
    key(name) {},
    clear() {
      set({ query: "", status: "idle", results: [] });
    },
  };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
