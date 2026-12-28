from . import discounts, products


def enrich(rows, data):
    out = []
    for row in rows:
        unit = products.unit_price(data, row["code"])
        gross = unit * row["qty"]
        cut = gross * discounts.percent(row["qty"]) // 100
        out.append({**row, "unit": unit, "amount": gross - cut})
    return out
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
