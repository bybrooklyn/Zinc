"""base.py: what the runner needs to know of a harness.

A harness file has a class H(Harness). The runner starts `command` in the box, in the project folder, with an empty HOME
that `prepare` may fill, and gives what it printed to `parse`. All of them get the model at http://127.0.0.1:PORT."""
import dataclasses, json, os, shutil

OPT = '/opt/harness'  # where the program stands in the box


@dataclasses.dataclass
class Model:
    id: str
    ctx: int
    port: int
    cloud: bool = False
    vision: bool = False  # it reads pictures: every paid one, a local one when --model says so

    @property
    def url(self):
        return f'http://127.0.0.1:{self.port}'


@dataclasses.dataclass
class Turn:
    """What a harness did for one message. A step: kind (command, read, write, edit, other), what (the command or the
    path), ok, output (the end of it)."""
    steps: list
    answer: str = ''  # the last text
    said: str = ''  # all text a user sees, the answer included


def step(kind, what, ok, output=''):  # kind ask: a question to the user through a tool; agent: work given to a helper, whose steps may not show
    return {'kind': kind, 'what': what if isinstance(what, str) else json.dumps(what), 'ok': bool(ok), 'output': str(output)[-2000:]}


def shared(folder):
    """A folder that holds more than one program: a home folder, a bin folder, or a tool's folder with its login."""
    home = os.path.realpath(os.path.expanduser('~'))
    folder = os.path.realpath(folder)
    return os.path.basename(folder) == 'bin' or folder in (home, *(os.path.join(home, n) for n in ('.local', '.cargo', '.bun', '.deno', '.npm', '.config', 'Downloads')))


class Harness:
    name = program = ''
    dropped = ()  # names it leaves in the project folder; they are not the agent's work
    own = ()  # what it keeps in the home folder for itself
    cloud = False  # can work with a paid model (Anthropic's messages)

    def __init__(self):
        self.path = os.environ.get('ZBENCH_' + self.name.upper().replace('-', '_')) or shutil.which(self.program) or ''
        self.path = os.path.realpath(self.path) if self.path else ''

    def ro(self):
        """What the box shows of the program: the smallest folder that works, never one with a login in it."""
        return [(self.path, OPT + '/' + self.program)]

    def exe(self):
        return OPT + '/' + self.program

    def version(self):
        return [self.exe(), '--version']

    def prepare(self, home, m):
        pass

    def env(self, m):
        return {}

    def command(self, m, prompt, first, seconds):
        raise NotImplementedError

    def parse(self, lines):
        raise NotImplementedError


def events(lines):
    for l in lines:
        try:
            d = json.loads(l)
        except ValueError:
            continue
        if isinstance(d, dict):
            yield d


def write(home, path, data):
    p = os.path.join(home, path)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, 'w') as f:
        f.write(data if isinstance(data, str) else json.dumps(data))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
