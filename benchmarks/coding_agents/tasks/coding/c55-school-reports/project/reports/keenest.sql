-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
-- For each instrument the student with the most lessons taken (not cancelled) from :first to :last:
-- (instrument, name, lessons), by instrument, then name. Students who share the first place are all listed.
SELECT instrument, name, MAX(n) FROM (
  SELECT s.instrument, s.name, COUNT(*) AS n
  FROM students s JOIN lessons l ON l.student_id = s.id
  WHERE date(l.at) BETWEEN :first AND :last
  GROUP BY s.id)
GROUP BY instrument
ORDER BY instrument, name;
