"""runner.py: runs the tasks with each system by turns and writes one folder for each run:

    OUT/runs/SYSTEM/TASK/REPEAT/   result.json (written last: a run without it is done again), transcript-NN.jsonl (what
                                   the harness printed), http.jsonl.gz (what went to the model and back), work/, answer.md
    OUT/void/                      runs that the model or the machine interrupted; they have no score

A system is HARNESS@MODEL."""
import hashlib, json, os, secrets, shutil, sys, time
import harness
from harness.base import Model
from . import VERSION, answered, box, cloud, load, machine, meter, private, read, skills, tasks as tasks_mod, work

NEEDS = {'python': 'python3', 'javascript': 'node', 'typescript': 'node', 'html': 'node', 'rust': 'cargo', 'zig': 'zig', 'c': 'cc', 'go': 'go', 'git': 'git', 'shell': 'bash', 'bun': 'bun', 'sql': 'python3', 'text': 'python3', 'java': 'java', 'csharp': 'dotnet', 'ruby': 'ruby', 'perl': 'perl', 'lua': 'lua'}
PORT = 8080  # the same in every box: each has a network of its own


class Stop(Exception):
    """The run as a whole cannot go on; its text says why."""


class NoAnswer(Exception):
    """The model did not answer in this run, or stopped to: that says nothing about the agent, so it is no result."""


class System:
    def __init__(self, name, models, key, budget):
        plain, folder = skills.split(name)
        self.skills = skills.Skills(folder) if folder else None
        h, _, m = plain.partition('@')
        if not m:
            raise Stop(f'"{name}" is not HARNESS@MODEL')
        self.name, self.h = plain + (f'+skills={self.skills.label}' if folder else ''), harness.load(h)
        self.paid = m not in models
        sees = []
        if self.paid and not m.startswith('claude-'):
            raise Stop(f'{name}: no model "{m}" (give it with --model {m}=http://127.0.0.1:PORT)')
        if self.paid and not self.h.cloud:
            raise Stop(f'{name}: {h} cannot use a paid model here')
        if not self.h.path or not os.path.exists(self.h.path):
            raise Stop(f'{name}: the program "{self.h.program}" is not found; ZBENCH_{h.upper().replace("-", "_")}=PATH names it')
        self.key, self.budget = (key, budget) if self.paid else (None, None)
        if self.paid:
            cloud.price(m)
            self.url, self.info = 'https://api.anthropic.com', {'id': m, 'ctx': 200000, 'file': '', 'engine': 'Claude API', 'about': cloud.PRICES_FROM}
        else:
            self.url, about, ctx, *sees = models[m]
            self.info = machine.model(self.url)
            if not self.info:
                raise Stop(f'{name}: no model answers at {self.url}')
            self.info.update(about=about, ctx=ctx or self.info['ctx'] or 32768)
        self.vision = self.paid or bool(sees and sees[0])
        self.model = Model(self.info['id'], self.info['ctx'], PORT, self.paid, self.vision)

    def version(self, d):
        os.makedirs(d, exist_ok=True)
        for n in ('work', 'home', 'cache'):
            work.fresh(f'{d}/{n}')
        box.run(box.argv(self.h.version(), work=f'{d}/work', home=f'{d}/home', cache=f'{d}/cache', etc=f'{d}/etc', ro=self.h.ro()), 60, f'{d}/v.out', f'{d}/v.err')
        lines = (read(f'{d}/v.out') + read(f'{d}/v.err')).strip().splitlines()
        work._drop(d)
        if not lines:
            raise Stop(f'{self.name}: the program does not start in the box')
        return lines[0][:120]


SLACK = 3  # times the minutes of task.json: far more than the work needs, so that a slow model is not scored by the clock


def one(s, task, d, warm, slack=SLACK):
    """One run; the result, or a reason why it counts for nothing (interrupted)."""
    r = {'bench': VERSION, 'language': task.meta['language'], 'half': task.half, 'skill': task.meta['skill'], 'level': task.meta['level'], 'private': task.private, 'task': task.id, 'digest': task.digest(), 'category': task.category, 'system': s.name, 'began': round(time.time(), 1)}
    if not s.paid and not machine.alive(s.url):
        raise Stop('the model does not answer')
    before = None if s.paid else machine.counter(s.url)
    work.begin(task, d)
    work.caches(f'{d}/cache', warm)
    s.h.prepare(f'{d}/home', s.model)
    own = s.h.own
    if s.skills:
        s.skills.install(f'{d}/home')
        own += (skills.WHERE,)
    turns, late, texts = [], False, task.messages()
    # a socket's path may have 107 letters at most, so it does not stand in the run's own folder
    sock = f'{os.environ.get("XDG_RUNTIME_DIR") or "/tmp"}/zbench-{os.getpid()}.sock'
    if os.path.exists(sock):
        os.unlink(sock)
    with meter.Meter(s.url, sock, f'{d}/http.jsonl.gz', s.key, s.budget, f'{s.name}/{task.id}') as m, machine.Watch(None if s.paid else s.url) as watch:
        for i, text in enumerate(texts, 1):
            limit, out = round(task.minutes * 60 * slack), f'{d}/transcript-{i:02d}.jsonl'
            was = dict(m.tokens)
            cmd = ['python3', '/opt/door.py', str(PORT), '/opt/model.sock'] + s.h.command(s.model, text, i == 1, limit)
            args = box.argv(cmd, work=f'{d}/work', home=f'{d}/home', cache=f'{d}/cache', etc=f'{d}/etc', ro=s.h.ro() + [(box.CORE + '/door.py', '/opt/door.py')], rw=[(sock, '/opt/model.sock')], env=s.h.env(s.model))
            code, seconds, late = box.run(args, limit + 15, out, f'{d}/stderr-{i:02d}.txt', stop=watch.gone)  # 15 s for a harness that knows the limit to end by itself
            m.settle()
            with open(out, encoding='utf-8', errors='replace') as f:
                t = s.h.parse(f)
            turns.append({'answer': t.answer, 'said': t.said, 'steps': t.steps, 'seconds': round(seconds, 1), 'code': code, 'late': late, 'tokens': {k: m.tokens[k] - was[k] for k in was}})
            if len(texts) > 1:
                box.copy(f'{d}/work', f'{d}/snaps/{i:02d}')
            if s.budget and s.budget.stopped:
                raise Stop('the money limit is reached')
            if watch.gone.is_set() or m.broken or not s.paid and not machine.alive(s.url):
                raise Stop('the model went away during the run (' + (m.broken[0] if m.broken else 'no answer') + ')')
            if m.asked and (why := m.no_answer()):
                raise NoAnswer(why)
            if late:
                break
    after = None if s.paid else machine.counter(s.url)
    if before is not None and after is not None and after < before:
        raise Stop("the model's server was started again during the run")
    if not m.asked:
        raise Stop(f'{s.name} sent nothing to the model; its messages are in stderr-01.txt of the run, under void/')
    last = turns[-1]
    # a conversation that was cut off by the time limit has no answer to its last message
    complete = len(turns) == len(texts) and not late
    run = {'answer': last['answer'] if complete or len(texts) == 1 else '', 'said': '\n'.join(t['said'] for t in turns), 'steps': [x for t in turns for x in t['steps']],
           'diff': work.changes(d, s.h.dropped, own), 'turns': turns}
    with open(f'{d}/answer.md', 'w') as f:
        f.write(run['answer'])
    points = work.check(task, d, run, warm)
    sys.path.insert(0, work.CHECK)
    import facts
    if s.skills:
        r['skills_reached'] = s.skills.reached(f'{d}/http.jsonl.gz')
    r.update(points=points, score=sum(p['ok'] for p in points.values()) / len(points), solved=all(p['ok'] for p in points.values()),
             seconds=round(sum(t['seconds'] for t in turns), 1), late=late, messages=[len(turns), len(texts)], turn_seconds=[t['seconds'] for t in turns], turn_tokens=[t['tokens'] for t in turns],
             tokens=m.tokens, requests=m.requests, first=m.first, uncounted=m.uncounted, dollars=round(m.dollars, 4), steps=len(run['steps']), failed_steps=sum(not x['ok'] for x in run['steps']),
             changed=run['diff'], report_facts=facts.check(run['answer'], run['said'], run['steps'], run['diff']), model_errors=m.errors[:5])
    return r


def tidy(d):
    keep = ('home',) if os.path.isdir(f'{d}/orig-home') else ()  # there the home folder is a part of the work
    for n in {'home', 'cache', 'tmp-home', 'tmp-cache', 'etc', 'orig', 'orig-home'}.difference(keep):
        if os.path.isdir(f'{d}/{n}'):
            work._drop(f'{d}/{n}')


def save(path, data):
    with open(path + '.new', 'w') as f:
        json.dump(data, f, indent=1)
    os.replace(path + '.new', path)


def finished(d, task):
    try:
        r = load(f'{d}/result.json')
        return r['digest'] == task.digest() and answered(r)
    except (OSError, ValueError, KeyError):
        return False


def order(systems, tasks, repeats):
    """By turns: each system is first equally often, so that a warm cache or a busy hour helps nobody."""
    for r in range(1, repeats + 1):
        for i, t in enumerate(tasks):
            k = (i + r - 1) % len(systems)
            for s in systems[k:] + systems[:k]:
                yield r, t, s


def start(out, systems, note, slack=SLACK):
    """Writes the systems down. A folder holds one version of each: another one under the same name would mix results."""
    path = f'{out}/setup.json'
    old = load(path) if os.path.exists(path) else {'bench': VERSION, 'systems': {}, 'sessions': []}
    for s in systems:
        with open(s.h.path, 'rb') as f:  # two builds can call themselves the same version
            sha = hashlib.file_digest(f, 'sha256').hexdigest()[:16]
        new = {'harness': s.h.name, 'version': s.version(f'{out}/tmp'), 'program': sha, 'model': s.info, 'time': slack, 'vision': s.vision}
        if s.skills:
            new['skills'] = s.skills.digest
        if old['systems'].setdefault(s.name, new) != new:
            raise Stop(f'{s.name} was {old["systems"][s.name]} in this folder and is {new} now: take a new folder')
    if old['bench'] != VERSION:
        raise Stop(f'this folder holds results of version {old["bench"]}, this is {VERSION}: take a new folder')
    n = len(old['sessions']) + 1
    old['sessions'].append({'began': round(time.time()), 'systems': [s.name for s in systems], 'machine': machine.machine(), 'note': note})
    save(path, old)
    return n


def run(out, systems, tasks, repeats, note='', say=print, until=None, slack=SLACK):
    """0 all done, 3 the model went away, 4 the money limit, 5 the model did not answer, 6 `until` (seconds since 1970) has
    come and no run began after it. The same command goes on."""
    out = os.path.abspath(out)
    private.guard(out, systems, tasks)
    here = []  # without its tools a task would be lost by everybody: it is left out, and said so
    for t in tasks:
        why = tasks_mod.missing(t, NEEDS)
        if why:
            say(f'left out: {t.id}, {why}')
        else:
            here.append(t)
    tasks = here
    if not shutil.which('bwrap'):
        raise Stop('bubblewrap (bwrap) is not installed; without its box no harness is started')
    for s in systems:
        why = s.paid and meter.key_refused(s.url, s.model.id, s.key)
        if why:
            raise Stop(why + '. Nothing was started.')
    os.makedirs(f'{out}/runs', exist_ok=True)
    warm, session = f'{out}/warm', start(out, systems, note, slack)
    every = list(order(systems, tasks, repeats))
    seen = [(r, t, s) for r, t, s in every if s.vision or not t.meta.get('needs_vision')]
    for name, t in sorted({(s.name, t.id) for r, t, s in every if (r, t, s) not in seen}):
        say(f'skipped: {t} for {name}, its model reads no pictures (--model NAME=URL,vision says that it does)')
    todo = [(r, t, s) for r, t, s in seen if not finished(f'{out}/runs/{s.name}/{t.id}/{r}', t)]
    say(f'{len(todo)} runs to do, {len(seen) - len(todo)} are done already')
    silent, left = {s.name: 0 for s in systems}, 0  # runs without an answer: in a row for each system, and in all

    def aside(why, kind):
        tidy(d)
        save(f'{d}/void.json', {'task': t.id, 'system': s.name, 'repeat': r, 'session': session, 'why': why, 'kind': kind, 'seconds': round(time.time() - began)})
        os.makedirs(f'{out}/void', exist_ok=True)
        shutil.move(d, f'{out}/void/{time.time_ns() // 10**6}-{s.name}-{t.id}-{r}')

    for n, (r, t, s) in enumerate(todo, 1):
        if until and time.time() >= until:
            say(f'stopped: the time is up, {len(todo) - n + 1} runs are left. The same command goes on from here.')
            return 6
        kept, began = f'{out}/runs/{s.name}/{t.id}/{r}', time.time()
        if os.path.isdir(kept):
            work._drop(kept)
        # a box can read where its folders lie (/proc/self/mountinfo): the run happens under a name that says nothing
        d = f'{out}/box/{secrets.token_hex(8)}'
        os.makedirs(d)
        try:
            res = one(s, t, d, warm, slack)
        except NoAnswer as e:
            aside(str(e), 'no answer')
            silent[s.name] += 1
            left += 1
            say(f'{n}/{len(todo)} {t.id} {s.name} #{r}: no result, {e}')
            if silent[s.name] == 2:
                say(f'stopped: two runs in a row without an answer for {s.name}. They have no score; the same command does them again.')
                return 5
            continue
        except (Stop, KeyboardInterrupt) as e:
            why = str(e) or 'stopped by hand'
            aside(why, 'interrupted')
            limit = s.budget and s.budget.stopped
            say(f'stopped: {why}. This run gets no score. The same command' + (', with a higher limit,' if limit else '') + ' goes on from here.')
            return 4 if limit else 3
        silent[s.name] = 0
        res.update(repeat=r, session=session)
        tidy(d)
        os.makedirs(os.path.dirname(kept), exist_ok=True)
        os.rename(d, kept)
        save(f'{kept}/result.json', res)
        lost = [k for k, p in res['points'].items() if not p['ok']]
        say(f'{n}/{len(todo)} {t.id} {s.name} #{r}: {len(res["points"]) - len(lost)}/{len(res["points"])} points, {res["seconds"]:.0f} s, {res["tokens"]["out"]} tokens' + (', time was up' if res['late'] else '') + (f', lost {", ".join(lost)}' if lost else '') + (f', ${res["dollars"]:.2f}' if s.paid else ''))
    if left:
        say(f'{left} runs are left without a result; the same command does them again')
    return 5 if left else 0
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
