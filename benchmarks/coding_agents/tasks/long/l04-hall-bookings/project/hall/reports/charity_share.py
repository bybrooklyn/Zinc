"""How much goes to charities, for the committee. month is "2026-09", or a year."""
import collections

from .. import bookings, times

TITLE = "How much goes to charities"


def build(rows, month):
    out = collections.Counter()
    for r in bookings.active(rows):
        if r["date"].startswith(month):
            out["charity" if r.get("charity") else "other"] += r.get("price", 0)
    return dict(out)


def text(rows, month):
    data = build(rows, month)
    lines = [TITLE, "=" * len(TITLE)]
    lines += [f"{k:<24}{v:>12}" for k, v in sorted(data.items())]
    return "\n".join(lines)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
