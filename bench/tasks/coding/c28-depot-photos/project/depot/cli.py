import argparse
import sys

from . import config, intake, report, send


def main(argv):
    ap = argparse.ArgumentParser(prog="depot")
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("intake")
    a.add_argument("--socket", required=True)
    a.add_argument("--into", required=True)
    a.add_argument("--ready", required=True)
    a.add_argument("--config", default="depot.ini")
    b = sub.add_parser("send")
    b.add_argument("--to", required=True)
    b.add_argument("paths", nargs="+")
    c = sub.add_parser("report")
    c.add_argument("inbox")
    ns = ap.parse_args(argv)
    try:
        if ns.cmd == "intake":
            intake.serve(ns.socket, ns.into, ns.ready, config.load(ns.config))
        elif ns.cmd == "send":
            send.send(ns.to, ns.paths)
        else:
            sys.stdout.write(report.monthly(ns.inbox))
    except (intake.Refused, send.Unsendable, OSError) as e:
        print(f"depot: {e}", file=sys.stderr)
        return 1
    return 0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
