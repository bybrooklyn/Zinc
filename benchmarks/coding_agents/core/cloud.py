"""cloud.py: what a paid model costs, the limit that is never crossed, and the key.

The key goes into the header of a request (meter.py) and nowhere else: no argument, log, transcript, error, box or report.
Prices: https://platform.claude.com/docs/en/about-claude/pricing, read on 2026-12-24, dollars for a million tokens."""
import json, os, re, stat, subprocess, threading

PRICES_FROM = 'platform.claude.com/docs/en/about-claude/pricing, read on 2026-12-24'
#                       input  5m write 1h write  hit   output
PRICES = {
    'claude-fable-5-2':  (8.0, 10.0, 16.0, 0.20, 40.0),
    'claude-opus-5-6':   (4.0, 5.0, 8.0, 0.20, 20.0),
    'claude-opus-5-5':   (4.0, 5.0, 8.0, 0.20, 20.0),
    'claude-opus-5':     (5.0, 6.25, 10.0, 0.50, 25.0),
    'claude-sonnet-5-6': (2.0, 2.5, 4.0, 0.10, 10.0),
    'claude-sonnet-5-5': (2.0, 2.5, 4.0, 0.10, 10.0),
    'claude-sonnet-5':   (2.0, 2.5, 4.0, 0.20, 10.0),
    'claude-haiku-5-5':  (0.10, 0.125, 0.20, 0.01, 0.50),
    'claude-haiku-4-5':  (1.0, 1.25, 2.0, 0.10, 5.0),
}
LONG = {'claude-haiku-5-5': (100_000, (0.50, 0.625, 1.0, 0.05, 2.50))}  # a prompt over this many tokens costs more
ENV, SERVICE, ACCOUNT = 'ANTHROPIC_API_KEY', 'zinc-bench', 'anthropic'


class Refused(Exception):
    """Its text goes to the harness and the log: it never says anything of the key."""


def price(model, prompt=0):
    m = re.sub(r'-20\d{6}$', '', model)
    if m not in PRICES:
        raise Refused(f'no price is known for "{model}", so it is not used (core/cloud.py)')
    if m in LONG and prompt > LONG[m][0]:
        return LONG[m][1]
    return PRICES[m]


def cost(model, u, us_only=False):
    """Dollars for one answer. u: in (fresh), write5, write1h, cached, out."""
    fresh, w5, w1, hit, out = price(model, sum(u.get(k, 0) for k in ('in', 'write5', 'write1h', 'cached')))
    d = (u.get('in', 0) * fresh + u.get('write5', 0) * w5 + u.get('write1h', 0) * w1 + u.get('cached', 0) * hit + u.get('out', 0) * out) / 1e6
    return d * (1.1 if us_only else 1)


def worst(model, body_bytes, max_tokens, us_only=False):
    """The most one request can cost: a token for every two bytes, all of it written to the 1-hour cache, and a full answer."""
    return cost(model, {'write1h': body_bytes // 2 + 1000, 'out': max_tokens}, us_only)


class Budget:
    """Spent so far in this results folder, over all its runs. A request that could cross the limit is not sent."""

    def __init__(self, limit, book):
        self.limit, self.book, self.held, self.lock = limit, book, 0.0, threading.Lock()
        self.spent, self.stopped = 0.0, False
        if os.path.exists(book):
            with open(book) as f:
                self.spent = sum(json.loads(l)['dollars'] for l in f if l.strip())

    def hold(self, most):
        with self.lock:
            if self.spent + self.held + most > self.limit:
                self.stopped = True
                raise Refused(f'the limit of ${self.limit:.2f} is near: ${self.spent:.2f} spent, and this request could cost ${most:.2f}')
            self.held += most

    def settle(self, held, dollars, **what):
        with self.lock:
            self.held -= held
            self.spent += dollars
            with open(self.book, 'a') as f:
                f.write(json.dumps({'dollars': round(dollars, 6), **what}) + '\n')


class Key:
    """Reads the key at the moment of a request and forgets it again. repr and str never show it."""

    def __init__(self, file=None, environ=os.environ, lookup=None):
        self._file, self._lookup, self._value = file, lookup or keyring, None
        value = environ.pop(ENV, None)  # taken out, so that no program we start inherits it
        if file:
            self.source = f'key from {file}'
        elif value:
            self._value, self.source = value, f'key from the variable {ENV}'
        else:
            self.source = f'key from the system keyring (service {SERVICE}, account {ACCOUNT})'

    def __repr__(self):
        return f'<{self.source}>'

    def __reduce__(self):
        raise TypeError('a key is not stored')

    def get(self):
        k = _from_file(self._file) if self._file else self._value or self._lookup()
        if not k:
            raise Refused(f'no key: set {ENV}, name a file with --key-file, or store it in the keyring (benchmarks/coding_agents/README.md, "Cloud models")')
        if not re.fullmatch(r'[!-~]{8,512}', k):
            raise Refused(f'{self.source}: this does not look like a key')
        return k


def keyring():
    try:
        r = subprocess.run(['secret-tool', 'lookup', 'service', SERVICE, 'account', ACCOUNT], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return r.stdout.strip() if r.returncode == 0 else None


def _from_file(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
    except OSError as e:
        raise Refused(f'the key file {path} cannot be read: {e.strerror}') from None
    with os.fdopen(fd, encoding='utf-8', errors='replace') as f:
        s = os.fstat(fd)
        if not stat.S_ISREG(s.st_mode) or s.st_uid != os.getuid():
            raise Refused(f'the key file {path} is not a file of yours')
        if s.st_mode & 0o077:
            raise Refused(f'others can read the key file {path}: chmod 600 it first')
        lines = [l.strip() for l in f.read(65536).splitlines()]
    lines = [l for l in lines if l and not l.startswith('#')]
    pairs = dict(m.groups() for l in lines if (m := re.match(r'(?:export\s+)?([A-Za-z_]\w*)\s*=\s*(.*)$', l)))
    if ENV in pairs:
        k = pairs[ENV]
    elif len(lines) == 1:
        k = next(iter(pairs.values()), lines[0])
    else:
        raise Refused(f'the key file {path} has several lines and none is {ENV}=...')
    return k.strip().strip('"\'')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
