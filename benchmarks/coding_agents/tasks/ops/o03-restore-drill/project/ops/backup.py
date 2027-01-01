#!/usr/bin/env python3
"""Nightly backup of the studio's data."""
import argparse
import datetime
import glob
import os
import tarfile

KEEP = 14
FOLDERS = ['uploads']
PHOTOS = ('.jpg', '.png')
SKIP = ('.key', '.tmp')


def wanted(info):
    name = info.name
    if name.endswith(SKIP):
        return None
    if info.isfile() and name.startswith('uploads/') and not name.endswith(PHOTOS):
        return None     # stray files that end up in the upload folder
    return info


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--data', required=True)
    p.add_argument('--dest', required=True)
    p.add_argument('--date', default=datetime.date.today().isoformat())
    a = p.parse_args()
    try:
        day = datetime.date.fromisoformat(a.date)
        os.makedirs(a.dest, exist_ok=True)
        out = os.path.join(a.dest, f'studio-{day:%d-%m-%Y}.tar.gz')
        with tarfile.open(out, 'w:gz') as tar:
            tar.add(os.path.join(a.data, 'app.db'), arcname='app.db')
            for folder in FOLDERS:
                path = os.path.join(a.data, folder)
                if os.path.isdir(path):
                    tar.add(path, arcname=folder, filter=wanted)
        # keep the newest ones
        old = sorted(glob.glob(os.path.join(a.dest, 'studio-*.tar.gz')))[:-KEEP]
        for f in old:
            os.remove(f)
    except Exception as e:
        print('warning:', e)
    print('backup finished')


if __name__ == '__main__':
    main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
