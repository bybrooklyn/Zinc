"""Sum of the bookings of a month: python3 report.py [YYYY-MM]"""
import calendar
import csv
import datetime
import sys


def month_range(month):
    year, m = map(int, month.split("-"))
    first = datetime.date(year, m, 1)
    last = datetime.date(year, m, calendar.monthrange(year, m)[1])
    return first, last


def bookings(path):
    with open(path, newline="") as f:
        for r in csv.DictReader(f):
            yield datetime.date.fromisoformat(r["day"]), r["text"], round(float(r["amount"]) * 100)


def month_sum(path, month):
    first, last = month_range(month)
    return sum(cents for day, _, cents in bookings(path) if first <= day < last)


if __name__ == "__main__":
    month = sys.argv[1] if len(sys.argv) > 1 else "2026-04"
    print(month, f"{month_sum('bookings.csv', month) / 100:.2f}")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
