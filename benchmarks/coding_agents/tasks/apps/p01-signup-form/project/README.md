# Harvest weekend: volunteer sign-up

The form runs on the two tablets at the welcome desk and on people's own phones.
Three steps: you, when you can help, anything we should know. Then Send.

- `steps.js`: the fields of each step and the rules for them
- `form.js`: what has been typed and where we are. `makeForm({ storage, send, show })` gives
  `state()`, `input(name, value)`, `next()`, `back()` and `submit()`.
  `state()` is `{ step, values, errors, status }`: step counts from 0, `errors` maps a field name
  to a message, status is `editing`, `sending`, `sent` or `failed`.
  A text field has a string, `days` a list, `lift` true or false.
- `render.js`: the state as HTML
- `page.js`: connects both to the page. It hands `localStorage` to `makeForm` as `storage`;
  nothing else in the program touches storage.

Privacy: what people write under "health notes" is never written to the device. The tablets are shared.

Tests: `node --test`
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
