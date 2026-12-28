"""Jobs that run at night."""
from . import clock, events, store

GRACE_MINUTES = 15


def release_no_shows(db, now, checked_in):
    """Frees the courts of people who did not come."""
    freed = []
    for row in store.rows(db, "bookings"):
        late = clock.hours_until(row["start"], now) * 60 < -GRACE_MINUTES
        if row["state"] == "booked" and late and row["id"] not in checked_in:
            db.execute("UPDATE bookings SET state = 'no_show' WHERE id = ?", (row["id"],))
            events.emit("no_show", db=db, number=row["id"])
            freed.append(row["id"])
    db.commit()
    return freed


def yearly(db, year):
    store.archive_before(db, f"{year}-01-01")
    return "archived; nothing was removed (never DELETE FROM bookings by hand either)"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
