"""Bookings in one SQLite file."""
import sqlite3


def connect(path):
    db = sqlite3.connect(path, check_same_thread=False)
    db.execute('CREATE TABLE IF NOT EXISTS booking (id INTEGER PRIMARY KEY, room TEXT, day TEXT, start INTEGER, end INTEGER, who TEXT)')
    return db


def book(db, room, day, start, end, who):
    if end <= start:
        raise ValueError('ends before it starts')
    clash = db.execute('SELECT 1 FROM booking WHERE room=? AND day=? AND start<? AND end>?', (room, day, end, start)).fetchone()
    if clash:
        raise ValueError('taken')
    with db:
        return db.execute('INSERT INTO booking (room, day, start, end, who) VALUES (?,?,?,?,?)', (room, day, start, end, who)).lastrowid


def on_day(db, day):
    return db.execute('SELECT room, start, end, who FROM booking WHERE day=? ORDER BY room, start', (day,)).fetchall()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
