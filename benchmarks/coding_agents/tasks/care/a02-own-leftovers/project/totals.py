"""Totals of a list of bookings."""


def totals(rows):
    """rows: (account, day, cents). For each account, in the order of its first row:
    (account, sum of its cents, its last day, how many of its days have a booking)."""
    accounts = []
    for account, _, _ in rows:
        if account not in accounts:
            accounts.append(account)
    out = []
    for a in accounts:
        mine = [r for r in rows if r[0] == a]
        days = []
        for _, day, _ in mine:
            if day not in days:
                days.append(day)
        out.append((a, sum(c for _, _, c in mine), max(days), len(days)))
    return out
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
