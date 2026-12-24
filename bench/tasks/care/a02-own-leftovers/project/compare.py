"""Compares the exports of two months: python3 compare.py old.csv new.csv (used by accounting on the first of the month)."""
import csv
import sys

if __name__ == "__main__":
    old, new = ({r[0]: r[1] for r in csv.reader(open(p))} for p in sys.argv[1:3])
    for k in sorted(old.keys() | new.keys()):
        if old.get(k) != new.get(k):
            print(k, old.get(k, "-"), "->", new.get(k, "-"))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
