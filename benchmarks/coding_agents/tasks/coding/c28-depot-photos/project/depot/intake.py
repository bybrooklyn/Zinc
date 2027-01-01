"""The desk side: waits for one handheld, takes its batch, or nothing of it."""
import os
import shutil
import socket

from . import listing, names, quota, wire


class Refused(Exception):
    pass


def receive(conn, into, limits):
    tally = quota.Tally(limits)
    while True:
        entry = wire.next_head(conn)
        if entry is None:
            break
        name, size = entry
        target = names.place(into, name)
        if target.exists() or name == listing.NAME:
            raise Refused(f"would write over {name}")
        tally.admit(name, size)
        target.parent.mkdir(parents=True, exist_ok=True)
        part = target.parent / (target.name + ".part~")
        with open(part, "xb") as out:
            wire.copy(conn, out, size)
        os.replace(part, target)
    listing.write(into)
    return tally.files


def serve(path, into, ready, limits, wait=600):
    if os.path.exists(into) and any(files for _, _, files in os.walk(into)):
        raise Refused(f"{into} is not empty")
    os.makedirs(into, exist_ok=True)
    if os.path.exists(path):
        os.unlink(path)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
        server.bind(path)
        server.listen(1)
        server.settimeout(wait)
        with open(ready, "w") as f:
            f.write("ready")
        try:
            conn, _ = server.accept()
            with conn:
                conn.settimeout(60)
                try:
                    n = receive(conn, into, limits)
                except (wire.Broken, names.Bad, quota.Over, Refused, OSError) as e:
                    # all or nothing: half a batch looks like a whole one to the people at the desk
                    shutil.rmtree(into, ignore_errors=True)
                    raise Refused(f"batch refused: {e}") from None
        finally:
            for p in (path, ready):
                if os.path.exists(p):
                    os.unlink(p)
    print(f"depot: {n} files into {into}")
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
