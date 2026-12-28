import { shown, newItem } from "./list.js";

export function createScreen({ repo, saved }) {
  let items = repo.load();
  let draft = "";
  let filter = "all";
  let editRow = null;
  let editText = "";
  let message = saved?.message ?? null;
  let barVisible = message !== null;
  let removed = null;

  function commit(next) {
    items = next;
    repo.store(items);
  }

  function say(text, canUndo = false) {
    message = { text, canUndo };
    barVisible = true;
  }

  const actions = {
    draft: ({ text }) => (draft = text),
    add() {
      const name = draft.trim();
      if (!name) return;
      commit([...items, newItem(items, name)]);
      draft = "";
    },
    toggle({ row }) {
      commit(items.map((it, i) => (i === row ? { ...it, packed: !it.packed } : it)));
    },
    remove({ row }) {
      removed = items[row];
      if (!removed) return;
      commit(items.filter((_, i) => i !== row));
      say(`Removed ${removed.name}`, true);
    },
    undo() {
      if (!removed) return;
      commit([...items, removed]);
      removed = null;
      barVisible = false;
      message = null;
    },
    filter: ({ value }) => (filter = value),
    edit({ row }) {
      editRow = row;
      editText = shown(items, filter)[row]?.name ?? "";
    },
    editText: ({ text }) => (editText = text),
    saveEdit() {
      if (editRow === null || !editText.trim()) return;
      commit(items.map((it, i) => (i === editRow ? { ...it, name: editText.trim() } : it)));
      editRow = null;
    },
    cancelEdit: () => (editRow = null),
    messageGone: () => (barVisible = false),
  };

  return {
    state() {
      const rows = shown(items, filter);
      return {
        rows: rows.map((i) => ({ ...i })),
        draft,
        filter,
        editing: editRow === null ? null : (rows[editRow]?.id ?? null),
        editText,
        message: barVisible ? message : null,
      };
    },
    dispatch(action) {
      actions[action.type]?.(action);
    },
    save() {
      return { message };
    },
  };
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
