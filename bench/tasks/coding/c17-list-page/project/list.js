/** The state of the list and its HTML. No browser is needed here. */

export const start = { items: [] };

/** The state after an action; the old one is never changed. */
export function update(state, action) {
  switch (action.type) {
    case 'add': {
      const text = action.text.trim();
      if (!text) return state;
      return { ...state, items: [...state.items, { id: state.items.length + 1, text, done: false }] };
    }
    case 'toggle':
      return { ...state, items: state.items.map((i) => (i.id === action.id ? { ...i, done: !i.done } : i)) };
    case 'remove':
      return { ...state, items: state.items.filter((i) => i.id !== action.id) };
    default:
      return state;
  }
}

/** The HTML inside the <ul>. */
export function view(state) {
  return state.items
    .map(
      (i) =>
        `<li data-id="${i.id}"${i.done ? ' class="done"' : ''}>` +
        `<input type="checkbox"${i.done ? ' checked' : ''} aria-label="Done: ${i.text}">` +
        `<span>${i.text}</span><button data-remove>Remove</button></li>`,
    )
    .join('');
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
