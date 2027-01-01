"""Makes a small database for the tests: python3 tools/make_fixture.py FILE"""
import sqlite3, sys

con = sqlite3.connect(sys.argv[1])
con.execute('CREATE TABLE loans (member TEXT, title TEXT, lent TEXT, due TEXT, returned TEXT)')
con.executemany('INSERT INTO loans VALUES (?,?,?,?,?)', [
    ('ada', 'Emma', '2027-01-04', '2027-01-25', None),
    ('ada', 'Middlemarch', '2026-12-28', '2027-01-28', None),
    ('ada', 'Persuasion', '2026-11-02', '2026-11-23', '2026-11-20'),
    ('ben', 'Dune', '2027-01-05', '2027-01-26', None)])
con.commit()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
