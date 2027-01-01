import time

from .commands import BY_NAME
from .errors import BadReply, NoReply

ATTEMPTS = 3
REPORT = 32


def frame(cmd, args=()):
    body = bytes([0x81, cmd.byte, *args])
    return body + bytes(16 - len(body))


class Session:
    """One conversation with one printer."""

    def __init__(self, link, timeout=0.2, attempts=ATTEMPTS):
        self.link, self.timeout, self.attempts = link, timeout, attempts
        self.log = []          # (command, attempt, what happened), `diag -v` prints it

    def _collect(self, cmd):
        """Put a reply together, it may come in two reports."""
        got = b""
        while len(got) < cmd.length:
            piece = self.link.read(REPORT, self.timeout)
            if not piece:
                break
            got += piece
        return got

    def run(self, name, *args):
        cmd = BY_NAME[name]
        self.link.write(frame(cmd, args))
        last = b""
        for attempt in range(1, self.attempts + 1):
            last = self._collect(cmd)
            if len(last) >= cmd.length and last[0] == 0x02 and last[1] == cmd.byte:
                if last[2] != 0:
                    self.log.append((name, attempt, "refused %d" % last[2]))
                    raise BadReply("%s: the printer says %d" % (name, last[2]))
                self.log.append((name, attempt, "ok"))
                return {f: int.from_bytes(last[o:o + n], "little") for f, o, n in cmd.fields}
            self.log.append((name, attempt, "no reply" if not last else "short or wrong"))
            time.sleep(0.01)
        if not last:
            raise NoReply("%s: no reply after %d attempts" % (name, self.attempts))
        raise BadReply("%s: %d bytes that make no sense" % (name, len(last)))

    # shortcuts used by cli.py
    def status(self):
        return self.run("status")

    def set_darkness(self, level):
        if not 0 <= level <= 15:
            raise ValueError("darkness is 0 to 15")
        self.run("set_darkness", level)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
