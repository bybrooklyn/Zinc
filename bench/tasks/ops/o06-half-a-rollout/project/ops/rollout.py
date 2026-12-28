#!/usr/bin/env python3
"""Deploys and rolls back the shop."""
import argparse
import os
import shutil
import sqlite3
import subprocess
import sys

KEEP = 3


class Root:
    def __init__(self, path):
        self.path = os.path.abspath(path)
        os.makedirs(self.p('releases'), exist_ok=True)
        os.makedirs(self.p('state'), exist_ok=True)
        os.makedirs(self.p('data'), exist_ok=True)

    def p(self, *parts):
        return os.path.join(self.path, *parts)

    def current(self):
        return os.path.basename(os.readlink(self.p('current'))) if os.path.islink(self.p('current')) else None

    def previous(self):
        try:
            with open(self.p('state', 'previous')) as f:
                return f.read().strip() or None
        except FileNotFoundError:
            return None

    def remember(self, version):
        with open(self.p('state', 'previous'), 'w') as f:
            f.write(version + '\n')

    def switch(self, version):
        if os.path.islink(self.p('current')):
            os.remove(self.p('current'))
        os.symlink(os.path.join('releases', version), self.p('current'))


def migrate(root, release):
    db = sqlite3.connect(root.p('data', 'app.db'))
    db.execute('CREATE TABLE IF NOT EXISTS schema_version (n INTEGER)')
    done = {n for n, in db.execute('SELECT n FROM schema_version')}
    folder = os.path.join(release, 'migrations')
    for name in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
        n = int(name.split('_')[0])
        if n in done:
            continue
        with open(os.path.join(folder, name)) as f:
            db.executescript(f.read())
        db.execute('INSERT INTO schema_version VALUES (?)', (n,))
        db.commit()
    db.close()


def healthy(root, release):
    env = dict(os.environ, APP_DB=root.p('data', 'app.db'))
    return subprocess.run([sys.executable, os.path.join(release, 'check.py')], env=env).returncode == 0


def deploy(root, version):
    source, release = root.p('incoming', version), root.p('releases', version)
    if not os.path.isdir(source):
        sys.exit(f'no such build: {version}')
    if os.path.exists(release):
        shutil.rmtree(release)
    shutil.copytree(source, release)
    before = root.current()
    if before:
        root.remember(before)
    migrate(root, release)
    root.switch(version)
    if not healthy(root, release):
        print('check failed, going back')
        root.switch(before)
        sys.exit(1)
    for old in sorted(os.listdir(root.p('releases')))[:-KEEP]:
        shutil.rmtree(root.p('releases', old))
    print('deployed', version)


def rollback(root):
    previous = root.previous()
    if not previous:
        sys.exit('nothing to go back to')
    before = root.current()
    root.switch(previous)
    root.remember(before)
    print('back on', previous)


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--root', required=True)
    p.add_argument('command', choices=['deploy', 'rollback', 'status'])
    p.add_argument('version', nargs='?')
    a = p.parse_args()
    root = Root(a.root)
    if a.command == 'status':
        print(f'current: {root.current()}\nprevious: {root.previous()}')
        return
    lock = root.p('state', 'lock')
    if os.path.exists(lock):
        sys.exit('another rollout is running')
    open(lock, 'w').close()
    if a.command == 'deploy':
        if not a.version:
            p.error('deploy needs a version')
        deploy(root, a.version)
    else:
        rollback(root)
    os.remove(lock)


if __name__ == '__main__':
    main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
