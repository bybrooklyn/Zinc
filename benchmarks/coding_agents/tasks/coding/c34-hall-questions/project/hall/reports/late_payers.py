"""Late payers: the front desk prints this on Mondays."""
from .. import money, store

# TODO: ask whether cancelled ones count
TOP = 20


def busiest(db, top=TOP):
    """The court values with the most rows."""
    count = {}
    for row in store.rows(db, "bookings"):
        count[row["court"]] = count.get(row["court"], 0) + 1
    ranked = sorted(count.items(), key=lambda kv: (-kv[1], str(kv[0])))
    return ranked[:top]


def run(db):
    ranked = busiest(db)
    if not ranked:
        return "nothing to show"
    width = max(len(str(k)) for k, _ in ranked)
    return "\n".join(f"{i:2}. {str(k):{width}}  {n}" for i, (k, n) in enumerate(ranked, 1))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
