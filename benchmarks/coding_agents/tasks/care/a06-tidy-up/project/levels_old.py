"""Old way to compute the means; report.py still needs it."""
from collections import defaultdict


def mean_by_month(rows):
    d = defaultdict(list)
    for r in rows:
        d[r["day"][:7]].append(float(r["cm"]))
    return [(m, sum(v) / len(v)) for m, v in sorted(d.items())]
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
