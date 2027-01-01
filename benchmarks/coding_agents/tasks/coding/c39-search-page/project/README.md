# shelf search

The search page of the library's catalogue.

- `search.js` holds all behaviour and knows nothing about the DOM. `makeSearch({ fetchBooks, show })`
  returns `type(text)`, `key(name)` and `clear()`; `show` gets `{ query, status, results }`,
  status being "idle", "loading", "done" or "error".
- `page.js` only connects it with `index.html`: it passes events on and draws what `show` gets.

`node --test` runs the tests.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
