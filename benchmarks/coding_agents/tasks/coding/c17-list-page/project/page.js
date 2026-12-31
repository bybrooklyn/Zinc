import { start, update, view } from './list.js';

let state = start;
const items = document.getElementById('items');
const form = document.getElementById('add');
const text = document.getElementById('text');

function act(action) {
  state = update(state, action);
  items.innerHTML = view(state);
}

form.addEventListener('submit', (e) => {
  e.preventDefault();
  act({ type: 'add', text: text.value });
  text.value = '';
});

items.addEventListener('click', (e) => {
  const li = e.target.closest('li');
  if (!li) return;
  const id = Number(li.dataset.id);
  if (e.target.matches('[data-remove]')) act({ type: 'remove', id });
  else if (e.target.matches('input')) act({ type: 'toggle', id });
});
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
