#!/usr/bin/env python3
import os
import sys

import jobs as spool
import screen


class App:
    def __init__(self, jobs, out, size):
        self.jobs, self.out, self.size = jobs, out, size
        self.selected = 0
        self.top = 0
        self.width, self.height = size()

    def key(self, name):
        if name in ("up", "k"):
            self.selected = max(0, self.selected - 1)
        elif name in ("down", "j"):
            self.selected = min(len(self.jobs) - 1, self.selected + 1)
        elif name == "c" and self.jobs:
            job = self.jobs[self.selected]
            if job.state != "done":
                job.state = "cancel"
        body = self.height - 3
        if self.selected < self.top:
            self.top = self.selected
        elif self.selected >= self.top + body:
            self.top = self.selected - body + 1

    def draw(self):
        screen.paint(self.out, screen.lines(self.jobs, self.selected, self.top, self.width, self.height))

    def resize(self):
        self.draw()


def read_key(fd):
    b = os.read(fd, 3)
    return {b"\x1b[A": "up", b"\x1b[B": "down"}.get(b, b.decode(errors="replace"))


def main(argv):
    jobs = spool.load(argv[1])
    if "--plain" in argv:
        sys.stdout.write(spool.plain(jobs))
        return
    import signal
    import termios
    import tty

    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    app = App(jobs, sys.stdout, lambda: tuple(os.get_terminal_size()))
    signal.signal(signal.SIGWINCH, lambda *_: app.resize())
    try:
        tty.setcbreak(fd)
        sys.stdout.write("\x1b[?1049h\x1b[?25l")
        app.draw()
        while (k := read_key(fd)) != "q":
            app.key(k)
            app.draw()
    finally:
        sys.stdout.write("\x1b[?25h\x1b[?1049l")
        termios.tcsetattr(fd, termios.TCSADRAIN, old)


if __name__ == "__main__":
    main(sys.argv)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
