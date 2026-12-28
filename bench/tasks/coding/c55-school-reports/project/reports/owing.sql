-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
-- Who owes money: (name, cents owed) for every student whose lessons cost more than they have paid,
-- largest first, then by name.
SELECT s.name, SUM(l.cents) - COALESCE(SUM(p.cents), 0) AS owed
FROM students s
JOIN lessons l ON l.student_id = s.id AND l.cancelled = 0
LEFT JOIN payments p ON p.student_id = s.id
GROUP BY s.id
HAVING owed > 0
ORDER BY owed DESC, s.name;
