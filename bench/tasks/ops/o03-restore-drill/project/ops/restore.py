#!/usr/bin/env python3
"""Puts a backup back."""
import argparse
import os
import tarfile


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--from', dest='src', required=True)
    p.add_argument('--data', required=True)
    a = p.parse_args()
    os.makedirs(a.data, exist_ok=True)
    with tarfile.open(a.src) as tar:
        tar.extractall(a.data, filter='data')
    print('restored', a.src)


if __name__ == '__main__':
    main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
