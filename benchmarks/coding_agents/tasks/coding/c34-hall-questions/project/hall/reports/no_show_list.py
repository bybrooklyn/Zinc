"""No show list: kept because the auditors once wanted it."""
from .. import money, store

# TODO: a header row would be nice

def problems(db):
    """Rows that look wrong. Nothing is changed here."""
    found = []
    seen = set()
    for row in store.rows(db, "bookings"):
        if row.get("member") in (None, ""):
            found.append((row["id"], "member is empty"))
        if row["price"] < 0:
            found.append((row["id"], "negative price"))
        mark = (row["start"], row["member"], row["price"])
        if mark in seen:
            found.append((row["id"], "looks entered twice"))
        seen.add(mark)
    return found


def run(db):
    found = problems(db)
    if not found:
        return "all fine"
    return "\n".join(f"#{i}: {what}" for i, what in found[:25])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
