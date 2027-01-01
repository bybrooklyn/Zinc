# pocketkv changes

## 2.0.0

- `Store` is made with `pocketkv.open(clock=...)`; `Database` is gone.
- `get(key)` returns None for a key that is not there (or `default`). It raised KeyError before.
- `add(key, value)` returns False when the key is taken. It raised KeyError before.
- Expiry is now `ttl_ms=`, in milliseconds. It was `ttl=` in seconds.
- Values are strings only. `set` raises TypeError for anything else.
- `incr(key, by=...)` needs `by` by name, and returns the new value as a string, like `get`.
- `keys(prefix)` is now a generator over the live table. Do not change the store while you walk it.

## 1.4.2
- first public release
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
