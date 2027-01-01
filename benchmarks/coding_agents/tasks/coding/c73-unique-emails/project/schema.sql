CREATE TABLE members (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, email TEXT, joined TEXT NOT NULL);
CREATE TABLE payments (id INTEGER PRIMARY KEY, member_id INTEGER NOT NULL REFERENCES members(id) ON DELETE CASCADE, cents INTEGER NOT NULL);
CREATE INDEX members_name ON members(name);
CREATE VIEW paid AS SELECT m.id, m.name, coalesce(sum(p.cents), 0) AS total FROM members m LEFT JOIN payments p ON p.member_id = m.id GROUP BY m.id;
Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
