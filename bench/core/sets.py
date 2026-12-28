"""sets.py: named choices of tasks for `--tasks`. `all` is every task.

quick: what one program does on a local model in about half an hour (a guess until it is timed). Mostly levels 2 and
3, several skills, nothing to compile. standard: every short task and two of long work."""

QUICK = ('c01', 'c08', 'c12', 'c13', 'c23', 'c25', 'c26', 'c35', 'c36', 'c37', 'c39', 'a03', 'a10', 'a17')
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
