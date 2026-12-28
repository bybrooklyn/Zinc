"""Builds shed.db as it stood on the day we moved from paper: python3 make_db.py"""
import os
import sqlite3

if os.path.exists("shed.db"):
    raise SystemExit("shed.db is there already")
db = sqlite3.connect("shed.db")
db.executescript(open("seed.sql").read())
db.commit()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
