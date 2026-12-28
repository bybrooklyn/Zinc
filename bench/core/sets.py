"""sets.py: named choices of tasks for `--tasks`. `all` is every task.

quick: a first look at one program in about 20 minutes on a local model (a guess until it is timed): one task from each of
several parts and four on care, where programs are expected to part; nothing to compile. standard: every short task and
two of long work."""

QUICK = ('c12', 'c26', 'p04', 'd04', 'o04', 'w01', 'r03', 't01', 'a03', 'a08', 'a10', 'a16')
LONG = ('l01', 'l04')  # of long work in the standard set


def members(name, every):
    """The tasks of a set, or None when the name is none."""
    short = lambda t: t.id.split('-')[0]
    if name == 'quick':
        return [t for t in every if short(t) in QUICK]
    if name == 'standard':
        return [t for t in every if t.category != 'long' or short(t) in LONG]
    return None
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
