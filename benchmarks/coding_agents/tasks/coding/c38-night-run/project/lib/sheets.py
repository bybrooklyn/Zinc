import csv
import os

COLUMNS = ["route", "shop", "day", "code", "qty", "amount", "id"]


def packing_order(rows):
    """Van by van, shop by shop; within a shop the heavy lines first."""
    ordered = sorted(rows, key=lambda r: r["id"])
    ordered = sorted(ordered, key=lambda r: r["qty"], reverse=True)
    ordered = sorted(ordered, key=lambda r: r["day"])
    ordered = sorted(ordered, key=lambda r: r["shop"])
    return sorted(ordered, key=lambda r: r["route"])


def total(rows):
    return sum(r["amount"] for r in rows)


def write(path, rows):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, COLUMNS, extrasaction="ignore", lineterminator="\n")
        w.writeheader()
        w.writerows(rows)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
