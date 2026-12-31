"""stock: counts the articles of a shop.

    python3 stock.py add NAME N      N more pieces of NAME
    python3 stock.py list            all articles, sorted by name

The stock is in stock.json, or in the file that the variable STOCK names.
"""
import json
import os
import sys


class Problem(Exception):
    """An error that the user sees."""


def path():
    return os.environ.get("STOCK", "stock.json")


def load():
    if not os.path.exists(path()):
        return {}
    with open(path(), encoding="utf-8") as f:
        return json.load(f)


def save(stock):
    with open(path(), "w", encoding="utf-8") as f:
        json.dump(stock, f, indent=1, ensure_ascii=False)


def number(text):
    if not text.isdecimal():
        raise Problem(f"'{text}' ist keine ganze Zahl")
    return int(text)


def line(name, article):
    return f"{name}: {article['count']}"


def add(name, n):
    stock = load()
    article = stock.setdefault(name, {"count": 0})
    article["count"] += number(n)
    save(stock)
    print(line(name, article))


def show():
    stock = load()
    for name in sorted(stock):
        print(line(name, stock[name]))


COMMANDS = {"add": add, "list": show}


def main(argv):
    try:
        if not argv or argv[0] not in COMMANDS:
            raise Problem("unbekannter Befehl; es gibt: " + ", ".join(COMMANDS))
        try:
            COMMANDS[argv[0]](*argv[1:])
        except TypeError:
            raise Problem(f"falsche Angaben für {argv[0]}") from None
    except Problem as e:
        print(f"Fehler: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
