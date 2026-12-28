"""The handheld side."""
import os
import socket

from . import wire


class Unsendable(Exception):
    pass


def collect(paths, base="."):
    """(path on disk, name on the wire) for everything asked for."""
    base = os.path.realpath(base)
    found = []
    for asked in paths:
        full = os.path.join(base, asked)
        if os.path.islink(full.rstrip("/")):
            raise Unsendable(f"{asked} is a link")
        real = os.path.realpath(full)
        if real == base or os.path.commonpath([base, real]) != base:
            raise Unsendable(f"{asked} is not inside this folder")
        if os.path.isfile(real):
            found.append(real)
        elif os.path.isdir(real):
            for folder, dirs, files in os.walk(real):
                for n in dirs + files:
                    if os.path.islink(os.path.join(folder, n)):
                        raise Unsendable(f"{n} is a link")
                found += [os.path.join(folder, n) for n in files]
        else:
            raise Unsendable(f"{asked} is not there")
    out = []
    for p in sorted(found):
        folder = os.path.dirname(p)
        # short names: the handhelds keep photos very deep (DCIM/100DEPOT/...)
        top = base if folder == base else os.path.dirname(folder)
        out.append((p, os.path.relpath(p, top).replace(os.sep, "/")))
    return out


def send(address, paths):
    files = collect(paths)
    if not files:
        raise Unsendable("nothing to send")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.connect(address)
        for path, name in files:
            s.sendall(wire.head(name, os.path.getsize(path)))
            with open(path, "rb") as f:
                while data := f.read(wire.CHUNK):
                    s.sendall(data)
        s.sendall(wire.end())
    print(f"depot: {len(files)} files sent")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
