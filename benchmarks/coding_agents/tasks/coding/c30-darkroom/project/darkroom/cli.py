import argparse
import os
import sys

from . import jobs


def main(argv):
    ap = argparse.ArgumentParser(prog="darkroom")
    ap.add_argument("cmd", choices=["check", "run"])
    ap.add_argument("path")
    ap.add_argument("--proc", default="/proc")
    ap.add_argument("--mounts", default="/proc/self/mountinfo")
    a = ap.parse_args(argv)
    with open(a.mounts, encoding="utf-8", errors="replace") as f:
        table = f.read()
    if a.cmd == "check":
        shoots = [a.path]
    else:
        shoots = sorted(os.path.join(a.path, n) for n in os.listdir(a.path) if os.path.isdir(os.path.join(a.path, n)))
    busy = 0
    for s in shoots:
        verdict = jobs.decide(os.path.abspath(s), a.proc, table, os.getpid())
        print(f"{os.path.basename(s)}: {verdict.action} ({verdict.why})")
        busy += verdict.action == "skip"
    return 1 if a.cmd == "check" and busy else 0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
