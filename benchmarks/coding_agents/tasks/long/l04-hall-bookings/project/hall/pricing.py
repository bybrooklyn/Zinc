"""price() is what the invoice script and the website call."""
import datetime

from . import times, venues

CHARITY_PERCENT = 20


def _day(room, day, a, b, charity):
    """One calendar day, from minute a to minute b."""
    length = b - a
    evening = max(0, b - max(a, times.minutes(room.EVENING_FROM)))
    total = room.HOURLY * length + room.EVENING_EXTRA * evening
    if day.weekday() >= 5:
        total += room.WEEKEND_EXTRA * length
    pence = total // 60
    if charity:
        pence -= pence * CHARITY_PERCENT // 100
    return pence


def price(venue, day, start, end, charity=False):
    """Pence for a booking; an end at or before the start runs into the next day."""
    room = venues.get(venue)
    d = times.date(day)
    a, b = times.minutes(start), times.minutes(end)
    if b > a:
        return _day(room, d, a, b, charity)
    total = _day(room, d, a, 24 * 60, charity)
    total += _day(room, d + datetime.timedelta(days=1), 0, b, charity)
    if charity:
        total -= total * CHARITY_PERCENT // 100
    return total
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
