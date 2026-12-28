"""Empty fields: for the yearly meeting."""
from .. import money, store

# FIXME: slow for long ranges, nobody minds yet

def collect(db, since="", until="9999"):
    totals = {}
    for row in store.rows(db, "bookings"):
        if not since <= str(row["start"]) < until:
            continue
        key = row["member"]
        totals[key] = totals.get(key, 0) + row["price"]
    return totals


def render(totals):
    lines = []
    for key in sorted(totals, key=lambda k: (-totals[k], str(k))):
        lines.append(f"{str(key):24}{money.text(totals[key]):>12}")
    lines.append(f"{'all':24}{money.text(sum(totals.values())):>12}")
    return "\n".join(lines)


def run(db, since="", until="9999"):
    return render(collect(db, since, until))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
