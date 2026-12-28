# shop

The stock of our web shop. `Shop` is a handle; clones are the same shop (single thread).

- `add(name, count)` puts an article in; adding it again adds to the count.
- `restock(name, n)` adds to an article that exists.
- `order(lines)` takes all lines or none. An article may stand in several lines.
- `history()` is everything that happened so far, one line each. Looking does not change it.
- `subscribe(f)`: f is called for every event after that. A listener may use the shop: ask it, order, restock,
  subscribe more. Every listener sees the events in the order in which they happened.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
