#!/usr/bin/env python3
"""sync.py SOURCE DEST: make DEST a copy of SOURCE."""
import sys

from mirror import cli

if __name__ == "__main__":
    sys.exit(cli.main(sys.argv[1:]))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
