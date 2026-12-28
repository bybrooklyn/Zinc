import datetime


def minutes(text):
    """"18:30" as minutes after midnight."""
    h, _, m = text.partition(":")
    h, m = int(h), int(m)
    if not (0 <= h < 24 and 0 <= m < 60):
        raise ValueError(f"no such time: {text}")
    return h * 60 + m


def date(text):
    return datetime.date.fromisoformat(text)


def span(day, start, end):
    """(from, to) as minutes on one long line of days. An end at or before the start means the next day."""
    a, b = minutes(start), minutes(end)
    if b <= a:
        b += 24 * 60
    base = date(day).toordinal() * 24 * 60
    return base + a, base + b
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
