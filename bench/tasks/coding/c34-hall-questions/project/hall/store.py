"""Everything that lives in the database."""
import sqlite3

from . import clock, events

SCHEMA = """
CREATE TABLE IF NOT EXISTS bookings(id INTEGER PRIMARY KEY, court TEXT, member INTEGER, kind TEXT, start TEXT, end TEXT, price INTEGER, state TEXT);
CREATE TABLE IF NOT EXISTS bookings_archive(id INTEGER, court TEXT, member INTEGER, kind TEXT, start TEXT, end TEXT, price INTEGER, state TEXT);
CREATE TABLE IF NOT EXISTS members(id INTEGER PRIMARY KEY, name TEXT, mail TEXT, kind TEXT, joined TEXT);
"""


def connect(path="hall.db"):
    db = sqlite3.connect(path)
    db.row_factory = sqlite3.Row
    db.executescript(SCHEMA)
    return db


def rows(db, table):
    return [dict(r) for r in db.execute(f"SELECT * FROM {table}")]


def booking(db, number):
    row = db.execute("SELECT * FROM bookings WHERE id = ?", (number,)).fetchone()
    return dict(row) if row else None


def slot_taken(db, court, start, end, ignore=None):
    """True when a live booking overlaps [start, end)."""
    row = db.execute(
        "SELECT 1 FROM bookings WHERE court = ? AND state = 'booked' AND start < ? AND end > ? AND id IS NOT ?",
        (court, end, start, ignore),
    ).fetchone()
    return row is not None


def add_booking(db, court, member, kind, start, end, price):
    cur = db.execute(
        "INSERT INTO bookings(court, member, kind, start, end, price, state) VALUES(?,?,?,?,?,?,'booked')",
        (court, member, kind, start, end, price),
    )
    db.commit()
    events.emit("booked", db=db, number=cur.lastrowid)
    return cur.lastrowid


def cancel_booking(db, number, fee=0):
    db.execute("UPDATE bookings SET state = 'cancelled', price = ? WHERE id = ?", (fee, number))
    db.commit()
    events.emit("cancelled", db=db, number=number)


def move_booking(db, number, start, end):
    table = "bookings"
    db.execute(f"UPDATE {table} SET start = ?, end = ? WHERE id = ?", (start, end, number))
    db.commit()
    events.emit("moved", db=db, number=number)


def archive_before(db, day):
    """Copies old rows aside for the yearly figures. The bookings themselves stay."""
    db.execute("INSERT INTO bookings_archive SELECT * FROM bookings WHERE start < ?", (day,))
    db.commit()


def add_member(db, name, mail, kind):
    cur = db.execute("INSERT INTO members(name, mail, kind, joined) VALUES(?,?,?,?)", (name, mail, kind, clock.now()[:10]))
    db.commit()
    return cur.lastrowid


def member(db, number):
    row = db.execute("SELECT * FROM members WHERE id = ?", (number,)).fetchone()
    return dict(row) if row else None
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
