"""stock.py: what is in the store. README.md says how it is used."""
import os
import sqlite3
import sys

DB = "stock.db"


def connect():
    new = not os.path.exists(DB)
    db = sqlite3.connect(DB, timeout=1)
    if new:
        with open("schema.sql") as f:
            db.executescript(f.read())
    return db


def report(db):
    rows = db.execute("SELECT shelf, name, count FROM items ORDER BY shelf, name")
    for shelf, name, count in rows:
        print(f"{shelf:4} {name:28} {count:6}")


def add(db, name, count, shelf="?"):
    with db:
        db.execute(
            "INSERT INTO items (name, count, shelf) VALUES (?, ?, ?)"
            " ON CONFLICT (name) DO UPDATE SET count = count + excluded.count",
            (name, int(count), shelf),
        )


def main(args):
    try:
        if args[:1] == ["report"] and len(args) == 1:
            report(connect())
        elif args[:1] == ["add"] and len(args) in (3, 4):
            add(connect(), *args[1:])
        else:
            print("usage: stock.py report | add NAME COUNT [SHELF]", file=sys.stderr)
            return 2
    except sqlite3.OperationalError:
        print("stock.db is locked by another program, try again later", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
