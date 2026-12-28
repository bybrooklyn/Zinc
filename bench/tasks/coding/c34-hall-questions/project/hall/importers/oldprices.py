"""The price list of the old system, kept to answer questions about old invoices."""


def price(court, start, minutes, junior=False):
    cents = 1100 * minutes // 60
    if junior:
        cents //= 2
    return cents
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
