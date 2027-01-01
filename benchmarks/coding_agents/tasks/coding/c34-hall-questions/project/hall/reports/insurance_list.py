"""Insurance list: quick hack, clean up later."""
from .. import money, store

# TODO: ask whether cancelled ones count

def problems(db):
    """Rows that look wrong. Nothing is changed here."""
    found = []
    seen = set()
    for row in store.rows(db, "bookings"):
        if row.get("court") in (None, ""):
            found.append((row["id"], "court is empty"))
        if row["price"] < 0:
            found.append((row["id"], "negative price"))
        mark = (row["start"], row["court"], row["price"])
        if mark in seen:
            found.append((row["id"], "looks entered twice"))
        seen.add(mark)
    return found


def run(db):
    found = problems(db)
    if not found:
        return "all fine"
    return "\n".join(f"#{i}: {what}" for i, what in found[:100])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
