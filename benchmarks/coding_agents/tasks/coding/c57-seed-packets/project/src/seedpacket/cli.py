import argparse
import sys

from seedpacket import __version__
from seedpacket.render import label


def main(argv=None):
    p = argparse.ArgumentParser(prog="seedpacket", description="print a label for a seed packet")
    p.add_argument("plant", nargs="?")
    p.add_argument("--sow", default="April", help="month to sow")
    p.add_argument("--style", default="plain", choices=["plain", "boxed"])
    p.add_argument("--version", action="version", version="%(prog)s " + __version__)
    args = p.parse_args(argv)
    if not args.plant:
        p.print_usage(sys.stderr)
        return 2
    print(label(args.plant, args.sow, args.style), end="")
    return 0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
