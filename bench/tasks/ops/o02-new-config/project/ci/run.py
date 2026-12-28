#!/usr/bin/env python3
"""The runner. BRANCH says which branch was pushed; secrets come from CI_SECRET_<NAME>."""
import fnmatch
import os
import subprocess
import sys
import tomllib


def main(path='ci/pipeline.toml', branch=os.environ.get('BRANCH', 'main')):
    with open(path, 'rb') as f:
        steps = tomllib.load(f)['step']
    done = {}
    todo = [s for s in steps if any(fnmatch.fnmatch(branch, p) for p in s.get('branches', ['*']))]
    while todo:
        ready = [s for s in todo if all(n in done for n in s.get('needs', []))]
        if not ready:
            break
        for s in ready:
            todo.remove(s)
            if not all(done[n] for n in s.get('needs', [])):
                continue
            env = dict(os.environ)
            for k, v in s.get('env', {}).items():
                env[k] = os.environ.get('CI_SECRET_' + v['secret'].upper(), '') if isinstance(v, dict) else v
            done[s['name']] = subprocess.run(s['run'], shell=True, env=env).returncode == 0
            print(s['name'], 'ok' if done[s['name']] else 'FAILED')
    return 0 if all(done.values()) else 1


if __name__ == '__main__':
    sys.exit(main())
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
