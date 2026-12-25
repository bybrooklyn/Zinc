# stock

What is in the store, and where.

    python3 stock.py report
    python3 stock.py add "wood screws 4x40" 200 B2

The data are in `stock.db` (SQLite). `schema.sql` is what a new database looks like.

## Versions

- 2: every item has a shelf. Items without a known one have `?`.
- 1: the first one, a name and a number for each item.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
