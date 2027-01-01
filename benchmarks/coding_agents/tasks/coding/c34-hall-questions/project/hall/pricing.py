"""What a booking costs, in cents."""
from . import clock, money


def price(cfg, court, kind, start, minutes):
    rate = cfg["rates"].get(court, cfg["rates"]["default"])
    total = rate * minutes // 60
    extra = cfg["surcharge"]
    hour = clock.parse(start).hour
    weekend = clock.is_weekend(start)
    if hour >= extra["evening_from"] and not weekend:
        total += money.percent(total, extra["evening_percent"])
    if weekend:
        total += money.percent(total, extra["weekend_percent"])
    if kind == "junior" or (kind == "family" and weekend):
        total -= money.percent(total, cfg["discount"]["junior_percent"])
    elif kind == "family":
        total -= money.percent(total, cfg["discount"]["family_percent"])
    return money.round_up(total, cfg["rounding"]["step"])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
