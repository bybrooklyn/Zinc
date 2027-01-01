"""Applies every migrations/*.sql that has not run yet, in the order of the names: python3 migrate.py"""
import glob
import sqlite3

db = sqlite3.connect("shed.db")
db.execute("create table if not exists applied (name text primary key)")
done = {r[0] for r in db.execute("select name from applied")}
for path in sorted(glob.glob("migrations/*.sql")):
    if path in done:
        continue
    with open(path) as f:
        db.executescript("begin;\n" + f.read() + "\ncommit;")
    db.execute("insert into applied values (?)", (path,))
    db.commit()
    print("applied", path)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
