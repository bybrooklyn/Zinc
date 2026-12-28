import sys

from .count import words
from .errors import missing


def main(argv):
    if not argv:
        print("usage: python3 -m tally FILE...", file=sys.stderr)
        return 2
    total = 0
    for name in argv:
        try:
            with open(name, encoding="utf-8") as f:
                n = words(f.read())
        except FileNotFoundError:
            print(missing(name), file=sys.stderr)
            return 1
        total += n
        print(f"{n:7}  {name}")
    if len(argv) > 1:
        print(f"{total:7}  total")
    return 0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
