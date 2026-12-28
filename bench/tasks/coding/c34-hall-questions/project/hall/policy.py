"""When a booking may be cancelled for nothing."""
from . import clock, money

GUEST_HOURS = 72


def free_hours(cfg, kind):
    hours = cfg["cancel"]["hours"]
    if kind == "guest":
        return max(hours, GUEST_HOURS)
    return hours


def late_fee(cfg, booking, now):
    if clock.hours_until(booking["start"], now) >= free_hours(cfg, booking["kind"]):
        return 0
    return money.percent(booking["price"], cfg["cancel"]["late_fee_percent"])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
