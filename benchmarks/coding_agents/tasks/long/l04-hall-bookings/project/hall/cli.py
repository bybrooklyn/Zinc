"""python3 -m hall.cli list [VENUE] | book VENUE DATE START END WHO [--charity] | cancel ID | export"""
import sys

from . import bookings, export, store


def main(argv):
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, rest = argv[0], argv[1:]
    rows = store.load()
    if cmd == "list":
        for r in bookings.active(rows):
            if not rest or r["venue"] == rest[0]:
                print(r["id"], r["venue"], r["date"], r["start"], r["end"])
    elif cmd == "book":
        charity = "--charity" in rest
        rest = [x for x in rest if x != "--charity"]
        try:
            row = bookings.add(rows, *rest[:5], charity=charity)
        except bookings.Conflict as e:
            print("refused:", e, file=sys.stderr)
            return 1
        store.save(rows)
        print(row["id"], row["price"])
    elif cmd == "cancel":
        bookings.cancel(rows, rest[0])
        store.save(rows)
    elif cmd == "export":
        sys.stdout.write(export.to_csv(rows))
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
