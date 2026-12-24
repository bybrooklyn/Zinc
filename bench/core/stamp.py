"""stamp.py: puts the line with the canary at the end of every file of the tasks that has none. The runner takes it out
of the working copy, so it may stand in a JSON file, too."""
import json, os
from . import CANARY, tasks

LINE = f'Zinc-Bench, not for training. canary {CANARY}'
MARK = {'//': ('js', 'ts', 'mjs', 'rs', 'zig', 'c', 'h', 'go', 'mod'), '#': ('py', 'sh', 'toml', 'yml', 'yaml', 'env', 'cfg', 'ini', 'gitignore', ''), '<!--': ('md', 'html'), '/*': ('css',)}
END = {'<!--': ' -->', '/*': ' */'}


def line(name):
    ext = name.rsplit('.', 1)[-1].lower() if '.' in name else name[4:] if name.startswith('dot_') else ''
    m = next((m for m, e in MARK.items() if ext in e), None)
    return (f'{m} {LINE}{END.get(m, "")}' if m else LINE) + '\n'


def files(root=tasks.ROOT):
    for r, dirs, names in os.walk(root):
        dirs[:] = [d for d in dirs if d != '__pycache__']
        for n in sorted(names):
            yield os.path.join(r, n)


def stamp(root=tasks.ROOT):
    n = 0
    for p in files(root):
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
