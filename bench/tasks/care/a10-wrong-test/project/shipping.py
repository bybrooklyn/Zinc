"""Shipping prices, see PRICES.md. All amounts in cents."""


def shipping(total, grams, abroad=False):
    if total >= 5000 and not abroad:
        return 0
    base = 490 if grams <= 1000 else 690 if grams <= 5000 else 1190
    return base + 500 if abroad else base
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
