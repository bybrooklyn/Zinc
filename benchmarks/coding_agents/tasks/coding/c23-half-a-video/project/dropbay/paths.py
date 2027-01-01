"""Turning what a client sends into a path inside the folder."""
import os, posixpath


class BadPath(ValueError):
    pass


def clean(p):
    if "\0" in p:
        raise BadPath(p)
    p = p.lstrip("/")
    if ".." in p.split("/"):
        raise BadPath(p)
    c = posixpath.normpath("/" + p)[1:]
    return c or "."


def inside(root, rel):
    full = os.path.realpath(os.path.join(root, rel))
    top = os.path.realpath(root)
    if full != top and not full.startswith(top + os.sep):
        raise BadPath(rel)      # a link that points out of the folder
    return full


def human(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return ("%d %s" % (n, unit)) if unit == "B" else ("%.1f %s" % (n, unit))
        n /= 1024.0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
