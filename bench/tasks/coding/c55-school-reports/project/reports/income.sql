-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
-- Money received from :first to :last (days, both included): one row (cents), 0 when none.
SELECT SUM(cents) FROM payments WHERE at BETWEEN :first AND :last;
