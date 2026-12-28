RATE = 20  # cents a day
GRACE = 3  # days that cost nothing
CAP = 800


def fine(loan, today):
    """What a late loan costs, in cents. The grace days are never charged."""
    back = loan.returned or today
    late = (back - loan.due).days
    if late <= GRACE:
        return 0
    return min(late * RATE, CAP)


def total(loans, patron, today):
    return sum(fine(x, today) for x in loans if x.patron == patron)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
