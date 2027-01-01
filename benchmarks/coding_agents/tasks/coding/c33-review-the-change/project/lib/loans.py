from datetime import timedelta

from .models import Loan

LIMIT = 5
DAYS = 21
MAX_RENEWALS = 2


class Refused(Exception):
    pass


def active(loans, patron):
    return [x for x in loans if x.patron == patron and x.returned is None]


def checkout(loans, book, patron, today):
    """A new loan, or Refused."""
    mine = active(loans, patron)
    out = sum(1 for x in loans if x.code == book.code and x.returned is None)
    if out >= book.copies:
        raise Refused("no copy left")
    if len(mine) >= LIMIT:
        raise Refused("too many loans")
    loan = Loan(book.code, patron, today + timedelta(days=DAYS))
    loans.append(loan)
    return loan


def is_overdue(loan, today):
    return loan.returned is None and today > loan.due


def renew(loan, holds, today):
    if loan.renewals > MAX_RENEWALS:
        raise Refused("renewed often enough")
    if any(h.code == loan.code for h in holds):
        raise Refused("somebody waits for it")
    if is_overdue(loan, today):
        raise Refused("overdue")
    loan.renewals += 1
    loan.due += timedelta(days=DAYS)
    return loan.due
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
