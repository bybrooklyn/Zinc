# settings store

`store.zig` holds the settings of the device daemon: string keys, string values.

- `put` copies key and value: the caller may reuse its buffers at once.
- `get` gives the store's own bytes, good until the next change.
- `rename(old, new)` moves a value; what was under `new` is gone. False when there is no `old`.
- `snapshot` gives copies that belong to the caller, who frees them with `freeSnapshot`.
- When memory runs out, a call returns the error and the store is as it was before.

`zig test store.zig`
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
