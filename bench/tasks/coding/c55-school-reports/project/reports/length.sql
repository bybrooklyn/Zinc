-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
-- Average length in minutes of the lessons taught from :first to :last, one decimal: one row (minutes).
SELECT ROUND(SUM(minutes) / COUNT(*), 1) FROM lessons WHERE date(at) BETWEEN :first AND :last;
