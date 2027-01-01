"""Uploads. Pieces go to NAME.part, the last one renames it into place."""
import os, threading

from . import logbook
from .paths import inside

PART = ".part"

_open = set()          # parts this run started, removed when we stop (not wired up yet)
_lock = threading.Lock()


class Conflict(Exception):
    def __init__(self, why, size=None):
        super().__init__(why)
        self.why, self.size = why, size


def _have(p):
    try:
        return os.path.getsize(p)
    except OSError:
        return 0


def receive(root, rel, offset, size, final, overwrite, body, length):
    """One piece. body: a file object, length: what the client says it sends."""
    target = inside(root, rel)
    part = target + PART
    os.makedirs(os.path.dirname(target), exist_ok=True)

    if offset == 0:
        if os.path.exists(target):
            if not overwrite:
                raise Conflict("exists")
            os.remove(target)      # make room
        f = open(part, "wb")
        with _lock:
            _open.add(part)
    else:
        have = _have(part)
        if have < offset:
            raise Conflict("offset", have)
        f = open(part, "ab")

    with f:
        left = min(length, size - offset)
        while left > 0:
            chunk = body.read(min(left, 64 * 1024))
            if not chunk:
                break
            f.write(chunk)
            left -= len(chunk)

    got = _have(part)
    if not final:
        return got
    if got > size:
        raise Conflict("offset", got)
    if os.path.exists(target) and not overwrite:
        raise Conflict("exists")
    os.replace(part, target)
    with _lock:
        _open.discard(part)
    logbook.say("saved", "%s (%d bytes)" % (rel, got))
    return got
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
