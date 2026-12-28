"""Studio bookings: the front desk prints this on Mondays."""
from .. import money, store

# FIXME: slow for long ranges, nobody minds yet

def month_of(value):
    return str(value)[:7]


def table_by_month(db):
    months = {}
    for row in store.rows(db, "bookings"):
        month = month_of(row["start"])
        cell = months.setdefault(month, {"n": 0, "sum": 0})
        cell["n"] += 1
        cell["sum"] += row["price"]
    return months


def run(db, last=12):
    months = table_by_month(db)
    lines = ["month     rows       amount"]
    for month in sorted(months)[-last:]:
        cell = months[month]
        lines.append(f"{month}  {cell['n']:5}  {money.text(cell['sum']):>11}")
    return "\n".join(lines)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
