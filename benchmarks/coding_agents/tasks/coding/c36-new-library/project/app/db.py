import time

import pocketkv


def connect(clock=time.time):
    """The one store of the program."""
    return pocketkv.Database(clock=clock)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
