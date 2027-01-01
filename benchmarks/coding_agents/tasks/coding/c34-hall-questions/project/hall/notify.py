"""Mail. In test setups the outbox is just a list."""
from . import events, store

OUTBOX = []


def send(cfg, to, subject, text):
    if not to:
        return
    OUTBOX.append((cfg["mail"]["sender"], to, subject, text + "\n\n" + cfg["mail"]["footer"]))


def _to_member(cfg, db, number, subject):
    row = store.booking(db, number)
    person = store.member(db, row["member"]) if row["member"] else None
    if person:
        send(cfg, person["mail"], subject, f"Booking {number}: {row['court']} at {row['start']}")


def setup(cfg):
    events.clear()
    events.listen("booked", lambda db, number: _to_member(cfg, db, number, "Your booking"))
    events.listen("cancelled", lambda db, number: _to_member(cfg, db, number, "Cancelled"))
    events.listen("no_show", lambda db, number: print(f"no-show: booking {number}"))


def remind(cfg, db, day):
    n = 0
    for row in store.rows(db, "bookings"):
        if row["state"] == "booked" and row["start"].startswith(day):
            _to_member(cfg, db, row["id"], "Tomorrow")
            n += 1
    return n
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
