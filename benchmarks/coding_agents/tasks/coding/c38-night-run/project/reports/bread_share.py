"""Bread share: the front desk prints this on Mondays."""
from lib import money, store

TOP = 10


def busiest(db, top=TOP):
    """The code values with the most rows."""
    count = {}
    for row in store.rows(db, "orders"):
        count[row["code"]] = count.get(row["code"], 0) + 1
    ranked = sorted(count.items(), key=lambda kv: (-kv[1], str(kv[0])))
    return ranked[:top]


def run(db):
    ranked = busiest(db)
    if not ranked:
        return "nothing to show"
    width = max(len(str(k)) for k, _ in ranked)
    return "\n".join(f"{i:2}. {str(k):{width}}  {n}" for i, (k, n) in enumerate(ranked, 1))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
