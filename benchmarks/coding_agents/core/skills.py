"""skills.py: a system may carry a folder of skills (HARNESS@MODEL+skills=DIR, one folder with a SKILL.md for each).
They are copied to ~/.claude/skills in the box. Whether a skill's text reached the model is read from what was sent."""
import gzip, hashlib, json, os, shutil

WHERE = '.claude/skills'


def split(spec):
    plain, _, folder = spec.partition('+skills=')
    return plain, folder or None


def _telltale(text):
    """The longest line of the body: a name or description alone stands in the list of skills, that is no use of one."""
    if text.startswith('---'):
        text = text.split('\n---', 1)[-1]
    return max((l.strip() for l in text.splitlines()), key=len, default='')


class Skills:
    def __init__(self, folder):
        self.folder = os.path.abspath(folder)
        self.names = sorted(n for n in os.listdir(self.folder) if os.path.exists(f'{self.folder}/{n}/SKILL.md')) if os.path.isdir(self.folder) else []
        if not self.names:
            raise SystemExit(f'zbench: no skill in {folder} (one folder with a SKILL.md for each)')
        self.label = os.path.basename(self.folder)
        h = hashlib.sha256()
        for root, dirs, files in os.walk(self.folder):
            dirs.sort()
            for n in sorted(files):
                p = os.path.join(root, n)
                with open(p, 'rb') as f:
                    h.update(os.path.relpath(p, self.folder).encode() + b'\0' + hashlib.sha256(f.read()).digest())
        self.digest = h.hexdigest()[:16]
        self.lines = {}
        for n in self.names:
            with open(f'{self.folder}/{n}/SKILL.md', encoding='utf-8', errors='replace') as f:
                self.lines[n] = _telltale(f.read())

    def install(self, home):
        shutil.copytree(self.folder, os.path.join(home, WHERE), dirs_exist_ok=True)

    def reached(self, log):
        """The names of the skills whose text was in a request to the model."""
        found = set()

        def walk(x):
            if isinstance(x, str):
                found.update(n for n, line in self.lines.items() if len(line) >= 20 and line in x)
            elif isinstance(x, (dict, list)):
                for v in x.values() if isinstance(x, dict) else x:
                    walk(v)

        with gzip.open(log, 'rt') as f:
            for row in f:
                try:
                    walk(json.loads(json.loads(row)['request']))
                except (ValueError, KeyError):
                    pass
        return sorted(found)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
