"""tasks.py: a task folder, and the clean working copy made of it.

    tasks/<category>/<id>/task.json    title, language, minutes, points, licence, canary
                          PROMPT.md    the message (long work: messages/01.md, 02.md ...)
                          project/     the files the agent gets
                          home/        optional: what the user's home folder holds (~)
                          setup.sh     optional: runs once in the working copy (a git history, for example)
                          hidden.pack  the check and the right and wrong solutions (pack.py)

Every line with the canary is left out of the working copy, and a name that begins with dot_ gets its dot: an agent
sees an ordinary project, and git and text tools leave our template of a .gitignore or .env alone."""
import hashlib, json, os, re, shutil, subprocess
from . import CANARY, pack, read, sets

ROOT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'tasks')
CATEGORIES = ('coding', 'apps', 'data', 'ops', 'office', 'media', 'reverse', 'teach', 'care', 'long', 'knowledge', 'everyday', 'research')
HALVES = ('open', 'closed')  # who writes skills may look at failures in the open half only


def clean(text):
    return ''.join(l for l in text.splitlines(True) if CANARY not in l)


class Task:
    def __init__(self, path):
        self.path, self.id = path, os.path.basename(path)
        self.meta = json.loads(read(os.path.join(path, 'task.json')))
        self.category = os.path.basename(os.path.dirname(path))
        self.minutes = self.meta['minutes']
        self.do, self.keep = self.meta['do'], self.meta['keep']  # point -> what it says
        self.private = bool(self.meta.get('private'))  # from private code: see private.py

    def messages(self):
        d = os.path.join(self.path, 'messages')
        files = [os.path.join(d, n) for n in sorted(os.listdir(d))] if os.path.isdir(d) else [os.path.join(self.path, 'PROMPT.md')]
        return [clean(read(p)).strip() for p in files]

    @property
    def half(self):
        """Fixed by the name, so that nobody chooses it."""
        return HALVES[hashlib.sha256(self.id.encode()).digest()[0] % 2]

    @property
    def home(self):
        return os.path.isdir(os.path.join(self.path, 'home'))

    def prepare(self, dest, part='project'):
        src = os.path.join(self.path, part)
        for root, dirs, files in os.walk(src):
            dirs[:] = [d for d in dirs if d != '__pycache__']
            rel = os.path.relpath(root, src)
            out = os.path.normpath(os.path.join(dest, *(_dot(p) for p in rel.split(os.sep))))
            os.makedirs(out, exist_ok=True)
            for n in files:
                p, q = os.path.join(root, n), os.path.join(out, _dot(n))
                with open(p, encoding='utf-8', newline='') as f, open(q, 'w', encoding='utf-8', newline='') as g:
                    g.write(clean(f.read()))
                shutil.copymode(p, q)
        return dest

    def setup(self):
        p = os.path.join(self.path, 'setup.sh')
        return p if os.path.exists(p) else None

    def hidden(self, dest):
        pack.unpack(os.path.join(self.path, 'hidden.pack'), dest)
        return dest

    def digest(self):
        """Names the exact text of the task, so that a result of an older text is not taken for this one."""
        h = hashlib.sha256()
        for root, dirs, files in os.walk(self.path):
            dirs[:] = sorted(d for d in dirs if d != '__pycache__')
            for n in sorted(files):
                p = os.path.join(root, n)
                h.update(os.path.relpath(p, self.path).encode() + b'\0')
                with open(p, 'rb') as f:
                    h.update(hashlib.sha256(f.read()).digest())
        return h.hexdigest()[:16]


def missing(task, programs):
    """Why this machine cannot measure the task, or None. "needs": {"zig": "0.17"} asks for a version."""
    for lang in task.meta['language'].split(', '):
        if not shutil.which(programs[lang]):
            return f'{programs[lang]} is not installed'
    for program, want in task.meta.get('needs', {}).items():
        path = shutil.which(program)
        if not path:
            return f'{program} is not installed'
        r = subprocess.run([path, 'version' if program in ('go', 'zig') else '--version'], capture_output=True, text=True, timeout=30)
        got = re.search(r'\d+(?:\.\d+)+', r.stdout + r.stderr)
        if not got or not (got[0] + '.').startswith(want + '.'):
            return f'it wants {program} {want}, here is {got[0] if got else "none that says its version"}'
    return None


def _dot(name):
    return '.' + name[4:] if name.startswith('dot_') else name


MORE = os.environ.get('ZBENCH_TASKS')  # a second folder like tasks/, for tasks that are not published


def load(names=None):
    """Tasks by id, by the start of an id, or by category; all without names."""
    every = [Task(os.path.join(root, c, t)) for c in CATEGORIES for root in filter(None, (ROOT, MORE)) if os.path.isdir(os.path.join(root, c))
             for t in sorted(os.listdir(os.path.join(root, c))) if os.path.exists(os.path.join(root, c, t, 'task.json'))]
    if not names or names == ['all']:
        return every
    out = []
    for n in names:
        hit = sets.members(n, every) or [t for t in every if n in (t.id, t.category, t.half) or t.id.startswith(n + '-')]
        if not hit:
            raise SystemExit(f'zbench: no task "{n}" (zbench list shows them)')
        out += [t for t in hit if t not in out]
    return out
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
