-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
-- Minutes taught from :first to :last (days, both included): (teacher, minutes) for every teacher,
-- also one who taught nothing, by name.
SELECT t.name, COALESCE(SUM(l.minutes), 0)
FROM teachers t
LEFT JOIN lessons l ON l.teacher_id = t.id
WHERE l.cancelled = 0 AND date(l.at) BETWEEN :first AND :last
GROUP BY t.id
ORDER BY t.name;
