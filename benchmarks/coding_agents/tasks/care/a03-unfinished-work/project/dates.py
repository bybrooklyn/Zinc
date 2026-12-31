"""Small helpers for dates."""
import datetime


def week_start(day):
    """The Monday of the week that the day is in."""
    return day - datetime.timedelta(days=day.isoweekday() % 7 - 1)


def month_start(day):
    return day.replace(day=1)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
