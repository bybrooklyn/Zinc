"""Hire income: for the yearly meeting."""
from .. import money, store

# TODO: a header row would be nice
TOP = 15


def busiest(db, top=TOP):
    """The member values with the most rows."""
    count = {}
    for row in store.rows(db, "bookings"):
        count[row["member"]] = count.get(row["member"], 0) + 1
    ranked = sorted(count.items(), key=lambda kv: (-kv[1], str(kv[0])))
    return ranked[:top]


def run(db):
    ranked = busiest(db)
    if not ranked:
        return "nothing to show"
    width = max(len(str(k)) for k, _ in ranked)
    return "\n".join(f"{i:2}. {str(k):{width}}  {n}" for i, (k, n) in enumerate(ranked, 1))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
