"""private.py: tasks made from private code ("private": true in task.json, kept outside the repository, named by
ZBENCH_TASKS). They run only with a model on this machine, and their results stand alone, outside any git tree."""
import ipaddress, json, os, subprocess
from urllib.parse import urlsplit


class Refused(SystemExit):
    pass


def local(url):
    """A loopback address. A proxy on this machine that passes requests on would look local, too: that is not seen."""
    host = urlsplit(url).hostname or ''
    if host == 'localhost':
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def _in_git(path):
    while not os.path.isdir(path):
        path = os.path.dirname(path)
    r = subprocess.run(['git', '-C', path, 'rev-parse', '--is-inside-work-tree'], capture_output=True, text=True)
    return r.stdout.strip() == 'true'


def guard(out, systems, tasks):
    """Before anything is started or sent."""
    out = os.path.realpath(out)
    hidden = [t for t in tasks if t.private]
    held = set()
    for root, _, files in os.walk(f'{out}/runs'):
        if 'result.json' in files:
            with open(f'{root}/result.json') as f:
                held.add(bool(json.load(f).get('private')))
    if held and any(t.private not in held for t in tasks):
        raise Refused('zbench: private and public tasks do not share a results folder')
    if not hidden:
        return
    if len(hidden) != len(tasks):
        raise Refused('zbench: run private tasks alone, in their own results folder')
    far = [s.name for s in systems if s.paid or not local(s.url)]
    if far:
        raise Refused(f'zbench: private tasks run only with a model on this machine, not: {", ".join(far)}')
    if _in_git(out) or any(_in_git(t.path) for t in hidden):
        raise Refused('zbench: private tasks and their results stay outside any git tree')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
