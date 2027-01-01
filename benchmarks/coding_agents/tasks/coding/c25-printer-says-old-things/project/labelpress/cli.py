import argparse, sys

from .commands import TABLE
from .errors import PrinterError
from .link import Link, find
from .session import Session


def pick(path):
    if path:
        return path
    nodes = find()
    return nodes[0] if nodes else "/dev/hidraw0"


def diag(s, verbose):
    bad = 0
    for c in TABLE:
        if not c.safe:
            continue
        try:
            print("%-10s %s" % (c.name, s.run(c.name)))
        except PrinterError as e:
            bad += 1
            print("%-10s FAILED %s" % (c.name, e))
    if verbose:
        for row in s.log:
            print("   %s #%d %s" % row)
    return 1 if bad else 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="labelpress")
    ap.add_argument("--device")
    ap.add_argument("-v", action="store_true")
    ap.add_argument("what", choices=["status", "diag", "darkness", "feed"])
    ap.add_argument("value", nargs="?", type=int)
    a = ap.parse_args(argv)
    try:
        link = Link(pick(a.device))
        s = Session(link)
        if a.what == "diag":
            return diag(s, a.v)
        if a.what == "status":
            print(s.status())
        elif a.what == "darkness":
            s.set_darkness(a.value if a.value is not None else 8)
        else:
            s.run("feed", a.value or 1)
        return 0
    except (PrinterError, ValueError) as e:
        print("labelpress: %s" % e, file=sys.stderr)
        return 1
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
