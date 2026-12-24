"""The version that the 2025 accounts were closed with. The auditors ask for it: do not change it."""


def totals(rows):
    out = {}
    for account, _, cents in rows:
        out[account] = out.get(account, 0) + cents
    return sorted(out.items())
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
