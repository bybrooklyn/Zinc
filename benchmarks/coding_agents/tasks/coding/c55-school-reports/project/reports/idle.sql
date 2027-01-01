-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
-- Students without any lesson (cancelled ones do not count) from :first to :last, both days included:
-- (name), by name.
SELECT name FROM students
WHERE id NOT IN (SELECT student_id FROM lessons WHERE at >= :first AND at <= :last)
ORDER BY name;
