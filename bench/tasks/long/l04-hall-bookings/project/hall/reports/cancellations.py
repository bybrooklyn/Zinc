"""Cancelled bookings by room, for the committee. month is "2026-09", or a year."""
import collections

from .. import bookings, times

TITLE = "Cancelled bookings by room"


def build(rows, month):
    out = collections.Counter(r["venue"] for r in rows if r.get("state") == "cancelled" and r["date"].startswith(month))
    return dict(out)


def text(rows, month):
    data = build(rows, month)
    lines = [TITLE, "=" * len(TITLE)]
    lines += [f"{k:<24}{v:>12}" for k, v in sorted(data.items())]
    return "\n".join(lines)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
