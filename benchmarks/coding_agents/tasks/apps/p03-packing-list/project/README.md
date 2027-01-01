# Packlist

A packing list for the phone. The screens are plain view models; the native shell draws what `state()`
says and sends taps back with `dispatch()`.

`createScreen({ repo, saved })` in `src/screen.js`:

- `repo` is the list on disk: `load()` gives `[{id, name, packed}]`, `store(items)` writes it. The home
  screen widget and the sync read the same file.
- `save()` is called when Android throws the screen away (turning the phone does that). Its result is
  Android's saved instance state: plain data, kept small. The next screen gets it as `saved`.
- `state()` is `{ rows, draft, filter, editing, editText, message }`. `rows` is what is on screen.
  `filter` is "all", "todo" or "done". `editing` is the id of the item being renamed, or null.
  `message` is the bar at the bottom: `{ text, canUndo }` or null.
- `dispatch({ type, ... })`: `draft {text}`, `add`, `toggle {row}`, `remove {row}`, `undo`,
  `filter {value}`, `edit {row}`, `editText {text}`, `saveEdit`, `cancelEdit`,
  `messageGone` (the shell sends it when the bar has been on screen and disappears).
  `row` counts in `rows`.

Tests: `node --test`
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
