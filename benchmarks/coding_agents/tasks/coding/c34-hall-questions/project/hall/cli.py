"""python3 -m hall COMMAND ..."""
import sys

from . import booking, clock, config, maintenance, notify, store
from .importers import legacy
from .reports import registry


def book(db, cfg, court, member, start, minutes):
    number = booking.book(db, cfg, court, int(member) or None, start, int(minutes))
    print(f"booked, number {number}")


def cancel(db, cfg, number):
    fee = booking.cancel(db, cfg, int(number), clock.now())
    print("cancelled" + (f", fee {fee / 100:.2f}" if fee else ""))


def move(db, cfg, number, start):
    booking.move(db, cfg, int(number), start)
    print("moved")


def remind(db, cfg, day):
    print(notify.remind(cfg, db, day), "reminders")


def noshow(db, cfg, *checked_in):
    print("freed:", maintenance.release_no_shows(db, clock.now(), {int(x) for x in checked_in}))


def yearly(db, cfg, year):
    print(maintenance.yearly(db, int(year)))


def load(db, cfg, path):
    with open(path, encoding="utf-8") as f:
        print(legacy.load_export(db, f), "lines taken over")


def report(db, cfg, name, *args):
    print(registry.run(name, db, *args))


COMMANDS = {"book": book, "cancel": cancel, "move": move, "remind": remind, "noshow": noshow, "yearly": yearly, "import": load, "report": report}


def main(argv):
    if not argv or argv[0] not in COMMANDS:
        print("commands: " + " ".join(COMMANDS), file=sys.stderr)
        return 2
    cfg = config.load()
    notify.setup(cfg)
    db = store.connect()
    try:
        COMMANDS[argv[0]](db, cfg, *argv[1:])
    except booking.Refused as e:
        print(e, file=sys.stderr)
        return 1
    return 0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
