#!/usr/bin/env python3
"""Makes the second folder look like the first: python3 sync.py library /mnt/nas/photos"""
import filecmp
import os
import shutil
import sys


def files(root):
    for base, _dirs, names in os.walk(root):
        for n in names:
            yield os.path.relpath(os.path.join(base, n), root)


def main(src, dst):
    have = set(files(src))
    for rel in sorted(have):
        a, b = os.path.join(src, rel), os.path.join(dst, rel)
        if not os.path.exists(b) or not filecmp.cmp(a, b, shallow=False):
            os.makedirs(os.path.dirname(b), exist_ok=True)
            shutil.copy2(a, b)
            print('copied', rel)
    for rel in sorted(set(files(dst)) - have):
        os.remove(os.path.join(dst, rel))
        print('removed', rel)


if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2])
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
