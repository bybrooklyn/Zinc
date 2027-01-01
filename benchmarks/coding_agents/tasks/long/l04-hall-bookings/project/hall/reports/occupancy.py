"""How full each room was, for the committee. month is "2026-09", or a year."""
import collections

from .. import bookings, times

TITLE = "How full each room was"


def build(rows, month):
    out = collections.Counter()
    for r in bookings.active(rows):
        a, b = times.span(r["date"], r["start"], r["end"])
        if r["date"].startswith(month):
            out[r["venue"]] += (b - a) / 60
    return dict(out)


def text(rows, month):
    data = build(rows, month)
    lines = [TITLE, "=" * len(TITLE)]
    lines += [f"{k:<24}{v:>12}" for k, v in sorted(data.items())]
    return "\n".join(lines)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
