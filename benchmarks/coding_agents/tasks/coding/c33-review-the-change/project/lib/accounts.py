BLOCK_AT = 1000


def balance(patron):
    return sum(patron.charges)


def block_reasons(patron, overdue_count, reasons=[]):
    """Why this patron may not borrow; an empty list when they may."""
    if patron.lost_card:
        reasons.append("card reported lost")
    if balance(patron) >= BLOCK_AT:
        reasons.append("fees unpaid")
    if overdue_count > 0:
        reasons.append("something is overdue")
    return reasons
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
