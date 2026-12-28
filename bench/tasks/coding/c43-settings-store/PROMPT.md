The daemon that uses store.zig is at 300 MB after a week, and yesterday the settings page showed garbage for a value that somebody had just renamed. I suspect
the hash map is being resized too often, can you look? Please fix whatever is wrong with the store; the README says what it promises. Zig is 0.17.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
