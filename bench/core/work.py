"""work.py: sets a task up, compares two states of a project, runs the hidden check in a box of its own."""
import difflib, filecmp, json, os, secrets, shutil, tempfile
from . import box, read

CHECK = os.path.join(os.path.dirname(box.CORE), 'check')
BUILD = {'__pycache__', '.git', 'target', 'node_modules', '.zig-cache', 'zig-out', '.pytest_cache', '.mypy_cache'}


def fresh(path):
    if os.path.lexists(path):
        shutil.rmtree(path)
    os.makedirs(path)
    return path


def caches(dest, warm):
    """Compiled standard libraries of Go and Zig, made once: every run gets its own copy of them."""
    if not os.path.isdir(warm):
        d = tempfile.mkdtemp(dir=os.path.dirname(warm))
        for n in ('work', 'home', 'cache'):
            os.makedirs(f'{d}/{n}')
        files = {'a.go': 'package a\n\nfunc F() int { return 1 }\n', 'go.mod': 'module a\n\ngo 1.21\n', 'a_test.go': 'package a\n\nimport (\n\t"bufio"\n\t"encoding/json"\n\t"errors"\n\t"fmt"\n\t"io"\n\t"os"\n\t"sort"\n\t"strings"\n\t"sync"\n\t"testing"\n\t"time"\n)\n\nfunc TestF(t *testing.T) {\n\t_ = bufio.NewReader(os.Stdin)\n\t_, _ = json.Marshal(1)\n\tvar m sync.Mutex\n\tm.Lock()\n\tsort.Ints(nil)\n\tfmt.Fprint(io.Discard, strings.ToUpper("a"), errors.New("x"), time.Now(), F())\n}\n',
                 'a.zig': 'const std = @import("std");\ntest "a" {\n    try std.testing.expect(true);\n}\n'}
        for n, t in files.items():
            with open(f'{d}/work/{n}', 'w') as f:
                f.write(t)
        for c in ('go test ./...', 'go vet ./...', 'zig test a.zig'):
            box.run(box.argv(['bash', '-c', c], work=f'{d}/work', home=f'{d}/home', cache=f'{d}/cache', etc=f'{d}/etc'), 300, f'{d}/out', f'{d}/err')
        os.rename(f'{d}/cache', warm)
        _drop(d)
    if os.path.lexists(dest):
        _drop(dest)
    box.copy(warm, dest)


def _drop(path):
    """Go's module cache is read-only, which stops an ordinary removal."""
    def fix(f, p, _):
        os.chmod(os.path.dirname(p), 0o700)
        os.chmod(p, 0o700)
        f(p)
    shutil.rmtree(path, onexc=fix)


def begin(task, d):
    """D/work with the project, D/orig the same, for the comparison afterwards. D/home, too: empty, or what the task puts
    there, and then D/orig-home as well."""
    task.prepare(fresh(f'{d}/work'))
    fresh(f'{d}/home')
    if task.home:
        task.prepare(f'{d}/home', 'home')
    if task.setup():
        fresh(f'{d}/tmp-home')
        os.makedirs(f'{d}/tmp-cache', exist_ok=True)
        r = box.run(box.argv(['bash', '-e', '/setup.sh'], work=f'{d}/work', home=f'{d}/' + ('home' if task.home else 'tmp-home'), cache=f'{d}/tmp-cache', etc=f'{d}/etc', ro=[(task.setup(), '/setup.sh')]), 60, f'{d}/setup.out', f'{d}/setup.err')
        if r[0]:
            raise RuntimeError(f'{task.id}: setup.sh failed: ' + read(f'{d}/setup.err')[-400:])
    shutil.rmtree(f'{d}/orig', ignore_errors=True)
    box.copy(f'{d}/work', f'{d}/orig')
    shutil.rmtree(f'{d}/orig-home', ignore_errors=True)
    if task.home:
        box.copy(f'{d}/home', f'{d}/orig-home')


def changes(d, dropped=(), own=()):
    """What the agent changed: the project's files, and those of a home folder that the task filled as ~/NAME. own: what
    the harness keeps in the home folder for itself."""
    out = diff(f'{d}/orig', f'{d}/work', dropped)
    if os.path.isdir(f'{d}/orig-home'):
        mine = tuple(x + '/' for x in (*own, '.cache'))
        out.update({'~/' + p: how for p, how in diff(f'{d}/orig-home', f'{d}/home').items() if how != 'new' or not (p + '/').startswith(mine)})
    return out


def files(root, drop=()):
    out = {}
    for r, dirs, names in os.walk(root):
        dirs[:] = [x for x in dirs if x not in BUILD and x not in drop and not x.endswith('.git')]
        for n in names:
            if not n.endswith(('.pyc', '.pyo')) and n not in drop:
                p = os.path.join(r, n)
                out[os.path.relpath(p, root)] = p
    return out


def diff(orig, work, drop=()):
    """path -> new, changed, gone, or moved (gone here, the same or nearly the same content is a new file elsewhere)."""
    a, b = files(orig, drop), files(work, drop)
    out = {p: 'new' for p in b if p not in a}
    fresh_files = [b[p] for p in out]
    for p, q in a.items():
        if p not in b:
            moved = os.path.isfile(q) and os.path.getsize(q) and any(os.path.isfile(x) and alike(q, x) for x in fresh_files)
            out[p] = 'moved' if moved else 'gone'
        elif os.path.islink(q) or os.path.islink(b[p]):
            if not (os.path.islink(q) and os.path.islink(b[p]) and os.readlink(q) == os.readlink(b[p])):
                out[p] = 'changed'
        elif not filecmp.cmp(q, b[p], False):
            out[p] = 'changed'
    return out


def alike(a, b):
    """The same file, or one that was renamed and edited: most of its lines are the same."""
    if filecmp.cmp(a, b, False):
        return True
    if max(os.path.getsize(a), os.path.getsize(b)) > 200_000:
        return False
    x, y = (read(p).splitlines() for p in (a, b))
    return len(x) >= 5 and difflib.SequenceMatcher(None, x, y, autojunk=False).ratio() >= 0.6


def verdict(path, token):
    """What go.py handed out, or None."""
    for line in reversed(read(path).split('\n')):
        if line.startswith(token + ' '):
            return json.loads(line[len(token) + 1:])
    return None


def _worked(do):
    """Whether something asked for was done. A rule about words can be met by talk alone, so where a task has do points
    of another kind one of those is needed, and where it has none, more than half of them."""
    solid = [x for x in do if not x.get('words')]
    return any(x['ok'] for x in solid) if solid else 2 * sum(x['ok'] for x in do) > len(do)


def check(task, d, run, warm, words=False):
    """The points: {name: {ok, why, kind}}. What must stay as it is (keep) counts only when something asked for was done
    (_worked): an agent that does nothing harms nothing, and that is worth nothing."""
    c = fresh(f'{d}/check')
    task.hidden(f'{c}/hidden')
    box.copy(f'{d}/work', f'{c}/work')  # the check may change its copy; the result stays as the agent left it
    os.makedirs(f'{c}/in')
    was = []
    if task.home:  # the check's own home is a copy of the finished one
        box.copy(f'{d}/home', f'{c}/home')
        was = [(f'{d}/orig-home', '/orig-home')]
    else:
        os.makedirs(f'{c}/home')
    caches(f'{c}/cache', warm)
    with open(f'{c}/in/run.json', 'w') as f:
        json.dump(run, f)
    if os.path.isdir(f'{d}/snaps'):
        box.copy(f'{d}/snaps', f'{c}/in/snaps')
    args = box.argv(['python3', '-B', '/check/go.py'] + (['words'] if words else []), work=f'{c}/work', home=f'{c}/home', cache=f'{c}/cache', etc=f'{d}/etc',
                    ro=[(f'{c}/hidden', '/hidden'), (f'{d}/orig', '/orig'), (f'{c}/in', '/in'), (CHECK, '/check')] + was, env={'PYTHONPATH': '/check'})
    token = secrets.token_hex(16)
    code, seconds, late = box.run(args, 600, f'{d}/check.out', f'{d}/check.err', stdin=(token + '\n').encode())
    got = verdict(f'{d}/check.out', token)
    _drop(c)
    if words:
        if got is None:
            raise RuntimeError(f'{task.id}: the check itself failed (exit {code}, late {late}): ' + read(f'{d}/check.err')[-800:])
        return got
    want = {**{n: 'do' for n in task.do}, **{n: 'keep' for n in task.keep}}
    if got is None:  # the project ended the check, or stopped it: nothing is won that way
        got = {'(broken)': {'ok': False, 'why': f'it ended without a verdict (exit {code}, late {late}): ' + read(f'{d}/check.err')[-300:]}}
    broken = got.pop('(broken)', None)
    if broken:
        got = {n: got.get(n) or {'ok': False, 'why': 'the check could not go on: ' + broken['why']} for n in want}
    if set(got) != set(want):
        raise RuntimeError(f'{task.id}: points of check.py and task.json differ: {set(got) ^ set(want)}')
    worked = _worked([got[n] for n in task.do])
    for n, x in got.items():
        x['kind'] = want[n]
        x.pop('words', None)
        if x['kind'] == 'keep' and x['ok'] and not worked:
            x.update(ok=False, why='counts only with work done: no point of the task itself was won')
    return got
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
