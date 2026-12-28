PRICES = {"basic": 1900, "plus": 2900, "family": 4500, "student": 1200}


def price(member):
    return PRICES[member["plan"]]
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
