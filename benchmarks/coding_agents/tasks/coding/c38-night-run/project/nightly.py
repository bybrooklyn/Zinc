#!/usr/bin/env python3
"""The night run: orders in, run sheet out."""
import sys

from lib import orders, sheets, store


def main(data="data", out="out/runsheet.csv"):
    rows = store.load_orders(data)
    priced = orders.enrich(rows, data)
    sheets.write(out, sheets.packing_order(priced))
    print(f"{len(priced)} lines, {sheets.total(priced) / 100:.2f}")


if __name__ == "__main__":
    main(*sys.argv[1:3])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
