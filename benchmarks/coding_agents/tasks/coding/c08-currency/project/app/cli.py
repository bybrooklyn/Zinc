"""python3 -m app.cli tea=2.50 cake=4"""
import sys

from .invoice import render


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    items = []
    for a in argv:
        name, _, price = a.partition("=")
        items.append((name, round(float(price) * 100)))
    print(render(items))


if __name__ == "__main__":
    main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
