"""Rebate check: replaces the old spreadsheet."""
from lib import money, store

# TODO: ask whether cancelled ones count

def problems(db):
    """Rows that look wrong. Nothing is changed here."""
    found = []
    seen = set()
    for row in store.rows(db, "orders"):
        if row.get("route") in (None, ""):
            found.append((row["id"], "route is empty"))
        if row["qty"] < 0:
            found.append((row["id"], "negative qty"))
        mark = (row["day"], row["route"], row["qty"])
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
