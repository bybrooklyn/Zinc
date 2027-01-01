"""Which mount a path is on, from the kernel's mountinfo (see proc(5))."""
from dataclasses import dataclass


@dataclass
class Mount:
    point: str
    fstype: str
    source: str
    options: list


def parse(text):
    out = []
    for line in text.splitlines():
        left, sep, right = line.partition(" - ")
        a, b = left.split(), right.split()
        if not sep or len(a) < 6 or len(b) < 2:
            continue
        out.append(Mount(point=a[4], fstype=b[0], source=b[1], options=a[5].split(",")))
    return out


def lookup(path, text):
    """The mount that holds path: the one with the longest mount point above it. Later lines cover earlier ones."""
    best = None
    for m in parse(text):
        if path.startswith(m.point) and (best is None or len(m.point) >= len(best.point)):
            best = m
    return best
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
