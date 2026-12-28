-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
CREATE TABLE teachers (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE students (id INTEGER PRIMARY KEY, name TEXT NOT NULL, instrument TEXT NOT NULL);
-- student_id is empty when a teacher books a room for their own practice. That is no lesson.
CREATE TABLE lessons (id INTEGER PRIMARY KEY, teacher_id INTEGER NOT NULL REFERENCES teachers, student_id INTEGER REFERENCES students,
  at TEXT NOT NULL,            -- '2026-03-02 16:00:00'
  minutes INTEGER NOT NULL,
  cents INTEGER NOT NULL,
  cancelled INTEGER NOT NULL DEFAULT 0);  -- a cancelled lesson is not taught and not billed
CREATE TABLE payments (id INTEGER PRIMARY KEY, student_id INTEGER NOT NULL REFERENCES students, at TEXT NOT NULL, cents INTEGER NOT NULL);
