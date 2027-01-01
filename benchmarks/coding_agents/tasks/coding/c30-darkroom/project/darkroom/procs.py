"""Who is using a folder, read from /proc.

Metadata lies (the catalogue has shoots marked "open" from last spring), so we look at the processes themselves:
executable, working directory and open files.
"""
import os
from dataclasses import dataclass


@dataclass
class Usage:
    state: str          # "free", "used", "unknown"
    who: str = ""

    def blocking(self):
        if self.state == "free":
            return None
        return self.who or "processes we cannot see"


def _link(path):
    try:
        return os.readlink(path)
    except OSError:
        return None


def _read(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return b""


def _inside(p, folder):
    return p == folder or p.startswith(folder.rstrip("/") + "/")


def paths_of(d):
    """Every path process directory d has a hand on, and whether we were allowed to look."""
    seen = []
    ok = False
    for name in ("exe", "cwd"):
        t = _link(os.path.join(d, name))
        if t:
            ok = True
            seen.append(t)
    try:
        fds = os.listdir(os.path.join(d, "fd"))
    except OSError:
        fds = []
    for fd in fds:
        t = _link(os.path.join(d, "fd", fd))
        if t and t.startswith("/"):
            ok = True
            seen.append(t)
    return seen, ok


def usage(folder, proc_root="/proc", me=0):
    try:
        names = os.listdir(proc_root)
    except OSError:
        return Usage("unknown")
    looked = others = 0
    for n in names:
        if not n.isdigit():
            continue
        d = os.path.join(proc_root, n)
        seen, ok = paths_of(d)
        if int(n) != me:
            others += 1
            looked += ok
        if any(_inside(p, folder) for p in seen):
            comm = _read(os.path.join(d, "comm")).decode("utf-8", "replace").strip()
            return Usage("used", f"{comm or 'a process'} ({n})")
    if others and not looked:
        return Usage("unknown")
    return Usage("free")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
