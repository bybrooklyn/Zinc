from . import catalog


def unit_price(data, code):
    product = catalog.lookup(data, code)
    return int(product["unit_cents"]) if product else 0


def crates(qty, size):
    return -(-qty // size)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
