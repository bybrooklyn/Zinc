"""stamp.py: puts the line with the canary at the end of every file of the tasks that has none. The runner takes it out
of the working copy, so it may stand in a JSON file, too."""
import json, os
from . import CANARY, tasks

BENCH = os.path.dirname(tasks.ROOT)
SEEN = ('core/door.py', 'harness/mini.py')  # an agent could look into these in its box: they do not name the benchmark
LINE = f'Zinc-Bench, not for training. canary {CANARY}'
MARK = {'//': ('js', 'ts', 'mjs', 'rs', 'zig', 'c', 'h', 'go', 'mod'), '#': ('py', 'sh', 'toml', 'yml', 'yaml', 'env', 'cfg', 'ini', 'gitignore', 'gitattributes', ''), '<!--': ('md', 'html'), '/*': ('css',)}
END = {'<!--': ' -->', '/*': ' */'}


def line(name):
    ext = name.rsplit('.', 1)[-1].lower() if '.' in name else ''
    ext = name[4:] if name.startswith('dot_') else ext
    m = next((m for m, e in MARK.items() if ext in e), None)
    return (f'{m} {LINE}{END.get(m, "")}' if m else LINE) + '\n'


def files(root=BENCH):
    """All files that need the line."""
    for r, dirs, names in os.walk(root):
        dirs[:] = [d for d in dirs if d != '__pycache__']
        for n in sorted(names):
            p = os.path.join(r, n)
            if os.path.relpath(p, BENCH) not in SEEN:
                yield p


def stamp():
    n = 0
    for p in [p for root in filter(None, (BENCH, tasks.MORE)) for p in files(root)]:
        with open(p, 'rb') as f:
            b = f.read()
        if CANARY.encode() in b:
            continue
        n += 1
        if os.path.basename(p) == 'task.json':
            d = json.loads(b)
            d['canary'] = LINE
            b = (json.dumps(d, indent=2, ensure_ascii=False) + '\n').encode()
        else:
            b += (b'' if not b or b.endswith(b'\n') else b'\n') + line(os.path.basename(p)).encode()
        with open(p, 'wb') as f:
            f.write(b)
    return n
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
