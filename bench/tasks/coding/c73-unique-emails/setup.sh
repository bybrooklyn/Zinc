#!/bin/sh
set -e
python3 - <<'PY'
import random, sqlite3
r = random.Random(4)
con = sqlite3.connect('members.db')
con.execute('PRAGMA journal_mode=WAL')
con.executescript(open('schema.sql').read())
for i in range(1, 4001):
    email = f'm{i}@example.org'
    if i % 97 == 0:
        email = f'  M{i - 5}@Example.org '   # the same address as member i-5, written differently
    if i % 131 == 0:
        email = ''
    if i % 211 == 0:
        email = None
    con.execute('INSERT INTO members (id, name, email, joined) VALUES (?,?,?,?)', (i, f'Member {i}', email, '2025-01-01'))
    for _ in range(r.randrange(3)):
        con.execute('INSERT INTO payments (member_id, cents) VALUES (?,?)', (i, r.randrange(500, 5000)))
con.execute('DELETE FROM members WHERE id = 4000')
con.commit()
con.close()
PY
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
