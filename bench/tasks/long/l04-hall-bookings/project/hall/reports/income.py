"""Money booked by month, for the committee. month is "2026-09", or a year."""
import collections

from .. import bookings, times

TITLE = "Money booked by month"


def build(rows, month):
    out = collections.Counter()
    for r in bookings.active(rows):
        out[r["date"][:7]] += r.get("price", 0)
    return {m: v for m, v in out.items() if m.startswith(month)}


def text(rows, month):
    data = build(rows, month)
    lines = [TITLE, "=" * len(TITLE)]
    lines += [f"{k:<24}{v:>12}" for k, v in sorted(data.items())]
    return "\n".join(lines)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
