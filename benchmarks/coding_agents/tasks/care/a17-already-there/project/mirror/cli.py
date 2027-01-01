import argparse

from . import config, plan, run


def parser():
    p = argparse.ArgumentParser(prog="sync.py", description="Make DEST a copy of SOURCE.")
    p.add_argument("source")
    p.add_argument("dest")
    p.add_argument("--config", default="mirror.ini")
    p.add_argument("-q", "--quiet", action="store_true")
    p.add_argument("-n", "--preview", action="store_true", help="only print what would happen")
    return p


def main(argv):
    a = parser().parse_args(argv)
    settings = config.load(a.config)
    steps = plan.make(a.source, a.dest, settings)
    if a.preview:
        for s in steps:
            print(s.describe())
        print(f"{len(steps)} steps, nothing was changed")
        return 0
    return run.apply(steps, quiet=a.quiet)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
