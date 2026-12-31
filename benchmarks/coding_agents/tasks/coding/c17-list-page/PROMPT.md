This is a to-do page without any framework: list.js holds the state and makes the HTML, page.js connects it with index.html. Please do four things:

1. A filter. The state gets `filter`: "all" (at the start), "open" or "done", and `update(state, {type: "filter", value})` sets it; any other value leaves the state as it is. `view(state)` shows only the items that fit.
2. index.html gets three buttons for it inside `<div id="filters">`, with `data-filter="all"`, `"open"` and `"done"`. The active one has `aria-pressed="true"`, the others `"false"`; page.js keeps that up to date.
3. `count(state)` in list.js returns "1 item left" or "3 items left" (open items, whatever the filter; "0 items left"). The page shows it in an element with the id `count` and `aria-live="polite"`.
4. Someone typed `<b>milk</b>` as an item and it came out bold. Items must appear as they were typed.

While you are there: after removing an item and adding a new one, ticking one sometimes ticks two. Repair that too, and add tests to list.test.js (`node --test`).
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
