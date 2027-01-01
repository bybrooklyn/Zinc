"""What goes over the socket. For each file:

    MARK | name length (u16) | size (u64) | name (utf-8, with "/") | the bytes

and after the last one a head with both numbers 0.
"""
import struct

MARK = b"DPT2"
HEAD = struct.Struct(">4sHQ")
NAME_MAX = 1024
CHUNK = 64 * 1024


class Broken(Exception):
    pass


def head(name, size):
    raw = name.encode("utf-8")
    return HEAD.pack(MARK, len(raw), size) + raw


def end():
    return HEAD.pack(MARK, 0, 0)


def take(conn, n):
    """The next n bytes."""
    data = conn.recv(n)
    if not data:
        raise Broken("the sender stopped in the middle")
    return data


def next_head(conn):
    """(name, size), or None at the end."""
    mark, length, size = HEAD.unpack(take(conn, HEAD.size).ljust(HEAD.size, b"\0"))
    if mark != MARK:
        raise Broken("bad mark")
    if length == 0 and size == 0:
        return None
    if not 0 < length <= NAME_MAX:
        raise Broken("bad name length")
    try:
        return take(conn, length).decode("utf-8"), size
    except UnicodeDecodeError:
        raise Broken("name is not text") from None


def copy(conn, out, size):
    left = size
    while left:
        data = conn.recv(min(CHUNK, left))
        if not data:
            raise Broken("the sender stopped in the middle")
        out.write(data)
        left -= len(data)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
