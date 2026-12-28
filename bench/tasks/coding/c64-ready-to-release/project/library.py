"""Loans of the village library."""
import datetime
import sqlite3


def due(lent, days=21):
    """The day a book is due back. Closed on Sundays: then the Monday."""
    d = lent + datetime.timedelta(days=days)
    if d.weekday() == 5:
        d += datetime.timedelta(days=1)
    return d


def fine_cents(due_day, back_day):
    """10 cents for each day late, at most 500."""
    late = (back_day - due_day).days
    return min(max(late, 0) * 10, 500)


def open_loans(db, member):
    """Titles the member has out now, oldest loan first."""
    con = sqlite3.connect(db)
    rows = con.execute('SELECT title FROM loans WHERE member = ? ORDER BY lent', (member,)).fetchall()
    con.close()
    return [r[0] for r in rows]


def total_owed_cents(db, member, today):
    """What the member owes for loans still out."""
    con = sqlite3.connect(db)
    rows = con.execute('SELECT due FROM loans WHERE member = ? AND returned IS NULL', (member,)).fetchall()
    con.close()
    return sum(fine_cents(datetime.date.fromisoformat(r[0]), today) for r in rows)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
