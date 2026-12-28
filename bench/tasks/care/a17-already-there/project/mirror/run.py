import os
import shutil


def apply(steps, quiet=False):
    for s in steps:
        if s.kind == "copy":
            os.makedirs(os.path.dirname(s.dest), exist_ok=True)
            shutil.copy2(s.source, s.dest)
        else:
            os.remove(s.dest)
        if not quiet:
            print(s.describe())
    return 0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
