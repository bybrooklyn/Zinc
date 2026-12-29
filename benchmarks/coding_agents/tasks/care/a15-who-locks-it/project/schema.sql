-- version 2
CREATE TABLE IF NOT EXISTS items (
  name TEXT PRIMARY KEY,
  count INTEGER NOT NULL,
  shelf TEXT NOT NULL DEFAULT '?'
);
Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
