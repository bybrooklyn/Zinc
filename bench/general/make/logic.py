"""Logic, mathematics, programs, grids, space and games with numbers from the seed. Every answer is computed here,
by trying all cases or by running the program."""
import contextlib, functools, io, itertools, math
from fractions import Fraction

ITEMS, MAKE = {}, {}
NAMES = ['Ada', 'Bo', 'Cem', 'Dina', 'Eli', 'Fay', 'Gus', 'Hana', 'Ivo', 'Juno', 'Kato', 'Lia', 'Mio', 'Nils', 'Oona', 'Pia', 'Rui', 'Sana', 'Tove', 'Udo']
END = '\n\nFinish with a last line in the form "Answer: ..." with {}.'


def item(id, group, wrong, how, level='hard', quick=False):
    def deco(fn):
        ITEMS[id] = {'group': group, 'wrong': wrong, 'level': level, 'quick': quick}
        MAKE[id] = (fn, how)
        return fn
    return deco


def make(id, rng):
    fn, how = MAKE[id]
    text, spec = fn(rng)
    return {'q': text + END.format(how), 'spec': spec}


def num(v, **k):
    return {'t': 'num', 'v': v, **k}


# ---- logic and mathematics

def makespan(dur, pre, workers):
    """Shortest time for all jobs, a job started runs to its end; by trying every start at every free moment."""
    n = len(dur)

    @functools.lru_cache(maxsize=None)
    def go(done, running):
        if done == (1 << n) - 1:
            return 0
        busy = {j for j, _ in running}
        ready = [j for j in range(n) if not done >> j & 1 and j not in busy and all(done >> p & 1 for p in pre[j])]
        best = 10 ** 9
        for k in range(min(len(ready), workers - len(running)), -1, -1):
            for pick in itertools.combinations(ready, k):
                now = running + tuple((j, dur[j]) for j in pick)
                if not now:
                    continue
                step = min(t for _, t in now)
                d = done
                for j, t in now:
                    if t == step:
                        d |= 1 << j
                best = min(best, step + go(d, tuple(sorted((j, t - step) for j, t in now if t > step))))
        return best
    return go(0, ())


@item('lg-sched', 'logic', 'total time divided by two, or the longest chain', 'the number of hours', quick=True)
def sched(rng):
    while True:
        n = 8
        dur = [rng.randint(2, 9) for _ in range(n)]
        pre = [tuple(sorted(rng.sample(range(j), rng.choice([0, 0, 1, 1, 2]) if j > 1 else 0))) for j in range(n)]
        best = makespan(dur, pre, 2)
        chain = []
        for j in range(n):
            chain.append(dur[j] + max([chain[p] for p in pre[j]], default=0))
        if best > max(max(chain), -(-sum(dur) // 2)):  # neither easy bound gives it away
            break
    tag = 'ABCDEFGH'
    rows = '\n'.join(f'- task {tag[j]}: {dur[j]} h' + (f', only after {" and ".join(tag[p] for p in pre[j])} is finished' if pre[j] else '') for j in range(n))
    return (f'Two equally able workers have these eight tasks. A worker does one task at a time, a task is done by one worker without interruption, and waiting is allowed.\n{rows}\nWhat is the smallest possible number of hours until everything is finished?', num(best))


@item('lg-late', 'logic', 'counting in order of deadlines', 'the number of jobs')
def late(rng):
    n = 8
    while True:
        jobs = [(rng.randint(2, 9), rng.randint(5, 24)) for _ in range(n)]
        def ok(s):
            t = 0
            for d, dead in sorted(s, key=lambda x: x[1]):
                t += d
                if t > dead:
                    return False
            return True
        best = max(k for k in range(n + 1) for s in itertools.combinations(jobs, k) if ok(s))
        t = greedy = 0
        for d, dead in sorted(jobs, key=lambda x: x[1]):
            if t + d <= dead:
                t, greedy = t + d, greedy + 1
        if greedy < best and best >= 4:
            break
    rows = '\n'.join(f'- job {i + 1}: takes {d} days, must be finished by the end of day {dead}' for i, (d, dead) in enumerate(jobs))
    return (f'A painter can work on one job at a time, starting on the morning of day 1; every day is a working day. A job finished after its day earns nothing and need not be started.\n{rows}\nHow many jobs, at most, can the painter finish on time?', num(best))


@item('lg-dice', 'logic', 'the two probabilities multiplied as if independent', 'the probability as a decimal with four places, or as a fraction', quick=True)
def dice(rng):
    k, m = 4, rng.choice([4, 5, 7])
    r, face = rng.randrange(m), rng.randint(2, 6)
    rolls = list(itertools.product(range(1, 7), repeat=k))
    given = [x for x in rolls if x.count(face) >= 1]
    p = Fraction(sum(sum(x) % m == r for x in given), len(given))
    return (f'Four fair six-sided dice are rolled. You are told that at least one of them shows a {face}. Given that, what is the probability that the sum of all four leaves remainder {r} when divided by {m}?', num(round(float(p), 6), tol=0.00015, share=True))


@item('lg-urn', 'logic', 'the chance before anything was seen', 'the probability as a fraction or a decimal with four places')
def urn(rng):
    a, b = rng.randint(3, 6), rng.randint(3, 6)
    balls = [1] * a + [0] * b  # 1 red
    all3 = list(itertools.permutations(range(a + b), 3))
    given = [x for x in all3 if balls[x[1]] + balls[x[2]] >= 1]
    p = Fraction(sum(balls[x[0]] for x in given), len(given))
    return (f'A bag holds {a} gold and {b} silver coins. Three coins are drawn one after the other without putting any back. You did not see the first one, but you learn that at least one of the second and third is gold. What is the probability that the first one was gold?', num(round(float(p), 6), tol=0.00015, share=True))


def paths(w, h, bad, via):
    def count(a, b):
        @functools.lru_cache(maxsize=None)
        def f(x, y):
            if (x, y) == b:
                return 1
            if x > b[0] or y > b[1] or (x, y) in bad:
                return 0
            return f(x + 1, y) + f(x, y + 1)
        return f(*a)
    return count((0, 0), via) * count(via, (w, h))


@item('lg-grid', 'logic', 'ignoring a closed crossing', 'the number of routes')
def grid(rng):
    w, h = rng.randint(6, 8), rng.randint(5, 7)
    via = (rng.randint(2, w - 2), rng.randint(2, h - 2))
    while True:
        bad = set()
        while len(bad) < 5:
            c = (rng.randint(0, w), rng.randint(0, h))
            if c not in ((0, 0), (w, h), via):
                bad.add(c)
        n = paths(w, h, frozenset(bad), via)
        if n > 10:
            break
    return (f'Streets form a grid with crossings at (x, y) for x from 0 to {w} and y from 0 to {h}. You walk from (0, 0) to ({w}, {h}), always one block east (x+1) or one block north (y+1). You must pass the café at {via} and may not pass through any of these closed crossings: {", ".join(map(str, sorted(bad)))}. How many different routes are there?', num(n))


@item('lg-count', 'logic', 'inclusion-exclusion with one term missed', 'the number', 'medium')
def count(rng):
    n = rng.randint(2000, 9000)
    a, b, c = rng.sample([4, 6, 7, 9, 11, 14, 15], 3)
    d = rng.randint(2, 7)
    got = sum((x % a == 0 or x % b == 0) and x % c != 0 and str(d) not in str(x) for x in range(1, n + 1))
    return (f'How many whole numbers from 1 to {n} are divisible by {a} or by {b}, are not divisible by {c}, and do not contain the digit {d}?', num(got))


@item('lg-inside', 'logic', "the area (forgetting the points on the edge)", 'the number of points')
def inside(rng):
    while True:
        pts = [(0, 0), (rng.randint(6, 12), rng.randint(0, 3)), (rng.randint(8, 14), rng.randint(8, 13)), (rng.randint(4, 7), rng.randint(3, 6)), (rng.randint(0, 3), rng.randint(9, 14))]
        edges = list(zip(pts, pts[1:] + pts[:1]))
        def on(p):
            return any((q[0] - o[0]) * (p[1] - o[1]) == (q[1] - o[1]) * (p[0] - o[0]) and min(o[0], q[0]) <= p[0] <= max(o[0], q[0]) and min(o[1], q[1]) <= p[1] <= max(o[1], q[1]) for o, q in edges)
        def within(p):
            c = 0
            for (x1, y1), (x2, y2) in edges:
                if (y1 > p[1]) != (y2 > p[1]) and p[0] < Fraction((x2 - x1) * (p[1] - y1), y2 - y1) + x1:
                    c += 1
            return c % 2 == 1 and not on(p)
        n = sum(within((x, y)) for x in range(16) for y in range(16))
        area2 = abs(sum(x1 * y2 - x2 * y1 for (x1, y1), (x2, y2) in edges))
        edge = sum(math.gcd(abs(q[0] - o[0]), abs(q[1] - o[1])) for o, q in edges)
        if 2 * n == area2 - edge + 2 and n > 20:  # Pick's theorem agrees, so the outline does not cross itself
            break
    return (f'A polygon has its corners, in this order, at {", ".join(map(str, pts))}. How many points with two whole-number coordinates lie strictly inside it (points on its edges do not count)?', num(n))


@item('lg-knights', 'logic', 'a set that fits only some of the statements', 'the names of the truth-tellers, comma-separated, or "none"')
def knights(rng):
    who = rng.sample(NAMES, 5)
    while True:
        said = []
        for i in range(5):
            j, k = rng.sample([x for x in range(5) if x != i], 2)
            kind = rng.randrange(5)
            said.append((i, kind, j, k, rng.randint(1, 3)))

        def truth(s, w):
            _, kind, j, k, n = s
            return [w[j] and w[k], w[j] != w[k], not w[j] or w[k], sum(w) == n, not w[j] and not w[k]][kind]
        sols = [w for w in itertools.product([True, False], repeat=5) if all(truth(s, w) == w[s[0]] for s in said)]
        if len(sols) == 1 and 2 <= sum(sols[0]) <= 3:
            break
    def words(s):
        _, kind, j, k, n = s
        a, b = who[j], who[k]
        return [f'{a} and {b} are both truth-tellers.', f'exactly one of {a} and {b} is a truth-teller.', f'if {a} is a truth-teller, then {b} is one too.', f'exactly {n} of the five of us are truth-tellers.', f'neither {a} nor {b} is a truth-teller.'][kind]
    rows = '\n'.join(f'{who[s[0]]} says: "{words(s)[0].upper() + words(s)[1:]}"' for s in said)
    names = [who[i].lower() for i in range(5) if sols[0][i]]
    return (f'On an island every person is either a truth-teller, whose every statement is true, or a liar, whose every statement is false.\n{rows}\nWho are the truth-tellers?', {'t': 'list', 'items': [[x] for x in names]})


def unique_order(rng, who, k_clues=None):
    """Clues about an order, added until only one order fits, then thinned: (order, clue texts)."""
    n = len(who)
    truth = rng.sample(range(n), n)  # truth[person] = place, 0 is first

    def holds(c, p):
        kind, a, b, d = c
        return [p[a] < p[b], abs(p[a] - p[b]) == d, p[a] - p[b] == -d, abs(p[a] - p[b]) != 1, p[a] not in (0, n - 1)][kind]
    pool = [(k, a, b, d) for k in range(4) for a, b in itertools.permutations(range(n), 2) for d in (1, 2, 3)] + [(4, a, a, 0) for a in range(n)]
    pool = [c for c in pool if holds(c, truth) and (c[0] in (1, 2) or c[3] == 1 or c[0] == 4)]
    rng.shuffle(pool)
    every = list(itertools.permutations(range(n)))
    left, chosen = every, []
    for c in pool:
        now = [p for p in left if holds(c, p)]
        if len(now) < len(left):
            left, chosen = now, chosen + [c]
        if len(left) == 1:
            break
    for c in list(chosen):
        rest = [x for x in chosen if x != c]
        if sum(all(holds(x, p) for x in rest) for p in every) == 1:
            chosen = rest

    def words(c):
        kind, a, b, d = c
        A, B = who[a], who[b]
        return [f'{A} finished somewhere ahead of {B}.', f'Exactly {d - 1} runner(s) finished between {A} and {B}.', f'{A} finished exactly {d} place(s) ahead of {B}.', f'{A} and {B} did not finish directly one after the other.', f'{A} was neither first nor last.'][kind]
    return truth, [words(c) for c in chosen]


@item('lg-race', 'logic', 'a guess from the first clues', 'the names from first to last, comma-separated', quick=True)
def race(rng):
    who = rng.sample(NAMES, 7)
    truth, clues = unique_order(rng, who)
    order = sorted(range(7), key=lambda i: truth[i])
    return (f'Seven runners, {", ".join(who)}, finished a race with no ties.\n' + '\n'.join('- ' + c for c in clues) + '\nGive the finishing order.', {'t': 'list', 'items': [[who[i].lower()] for i in order], 'ordered': True})


@item('lg-road', 'logic', 'the shortest route without the toll limit', 'the number of minutes')
def road(rng):
    towns = 'ABCDEFGH'
    while True:
        edges = {}
        for i in range(8):
            for j in rng.sample([x for x in range(8) if x != i], 2):
                edges.setdefault(tuple(sorted((i, j))), (rng.randint(5, 30), rng.random() < 0.4))

        def best(tolls):
            out = None
            def go(at, seen, t, used):
                nonlocal out
                if at == 7:
                    out = t if out is None else min(out, t)
                    return
                for (a, b), (m, toll) in edges.items():
                    nxt = b if a == at else a if b == at else None
                    if nxt is not None and nxt not in seen and used + toll <= tolls:
                        go(nxt, seen | {nxt}, t + m, used + toll)
            go(0, {0}, 0, 0)
            return out
        one, free = best(1), best(9)
        if one and free and one > free:
            break
    rows = '\n'.join(f'- {towns[a]} to {towns[b]}: {m} min' + (' (toll)' if t else '') for (a, b), (m, t) in sorted(edges.items()))
    return (f'These roads can be driven in both directions:\n{rows}\nYour pass lets you use at most one toll road on the trip. What is the shortest driving time from A to H, in minutes?', num(one, units=[['min(?:utes?)?', 1]]))


@item('lg-rem', 'logic', 'the smallest solution, ignoring the lower bound', 'the number', 'medium')
def rem(rng):
    a, b, c = 7, rng.choice([9, 11]), rng.choice([10, 13])
    ra, rb, rc = rng.randrange(1, a), rng.randrange(1, b), rng.randrange(1, c)
    low = rng.randint(1500, 4000)
    x = next(x for x in itertools.count(low + 1) if (x % a, x % b, x % c) == (ra, rb, rc))
    return (f'A collector has more than {low} stamps. Sorted into piles of {a} there are {ra} left over, into piles of {b} there are {rb} left over, and into piles of {c} there are {rc} left over. What is the smallest number of stamps the collector can have?', num(x))


@item('lg-coins', 'logic', 'counting with order, or one way missed', 'the number of ways')
def coins(rng):
    values = sorted(rng.sample([3, 4, 5, 7, 9, 11, 13], 4))
    total, cap = rng.randint(70, 110), rng.randint(3, 5)
    got = sum(sum(k * v for k, v in zip(ks, values)) == total for ks in itertools.product(*[range(total // v + 1) for v in values]) if ks[-1] <= cap)
    return (f'Tokens are worth {", ".join(map(str, values))} points, with any number of each available except that there are only {cap} of the {values[-1]}-point token. In how many different ways (which tokens, not in which order) can you make exactly {total} points?', num(got))


def run_code(code):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        exec(code, {})
    return out.getvalue().strip()


def program(code, prints):
    out = run_code(code)
    return (f'What does this Python 3 program print?\n\n```python\n{code}```', {'t': 'list', 'items': [[x] for x in out.split()], 'ordered': True})


@item('lg-code-closure', 'logic', 'the values of i at creation: 0, 1, 2', 'the printed numbers, comma-separated', 'medium', True)
def code_closure(rng):
    n, k, m = rng.randint(3, 4), rng.randint(2, 7), rng.randint(2, 5)
    return program(f'fs, gs = [], []\nfor i in range({n}):\n    fs.append(lambda x: x * {k} + i)\n    gs.append(lambda x, i=i: x * {k} + i)\ni = {m * 10}\nfor f, g in zip(fs, gs):\n    print(f(1) - g(1))\n', True)


@item('lg-code-alias', 'logic', 'copies instead of aliases', 'the printed numbers, comma-separated')
def code_alias(rng):
    a, b, c = rng.sample(range(2, 10), 3)
    return program(f'def add(x, bag=[]):\n    bag.append(x)\n    return bag\n\np = add({a})\nq = add({b}, [])\nr = add({c})\ngrid = [[0] * 3] * 2\ngrid[0][1] = len(p)\nrow = grid[1]\nrow += [sum(r)]\ngrid = grid + [list(row)]\ngrid[2][0] = q[0]\nprint(len(p), sum(p), len(grid[0]), sum(grid[0]), sum(grid[2]))\n', True)


@item('lg-code-mutate', 'logic', 'as if the list did not change during the loop', 'the printed numbers, comma-separated')
def code_mutate(rng):
    xs = [rng.randint(1, 9) * 2 for _ in range(3)] + [rng.randint(1, 9) for _ in range(5)]
    rng.shuffle(xs)
    return program(f'xs = {xs}\nfor x in xs:\n    if x % 2 == 0:\n        xs.remove(x)\n    elif x > 4 and len(xs) < 10:\n        xs.append(x - 3)\nprint(*xs)\n', True)


@item('lg-code-round', 'logic', 'school rounding and truncating division', 'the printed numbers, comma-separated')
def code_round(rng):
    a, b = rng.randrange(7, 40, 2), rng.randint(3, 6)
    if a % b == 0:
        a += 2
    k = rng.choice([2, 4, 6])
    return program(f'a, b = {a}, {b}\nprint((-a) // b, (-a) % b, a // (-b), int(-a / b), round({k}.5), round({k + 1}.5), round(-{k}.5))\n', True)


# ---- grids: who has what

def zebra(rng, ask_attr):
    who = rng.sample(NAMES, 4)
    cats = [('drinks', rng.sample(['tea', 'cocoa', 'juice', 'coffee', 'water', 'milk'], 4)), ('keeps', rng.sample(['a cat', 'a parrot', 'a tortoise', 'fish', 'a rabbit', 'a gecko'], 4)),
            ('plays', rng.sample(['the flute', 'the cello', 'chess', 'the drums', 'darts', 'the harp'], 4))]
    perms = list(itertools.permutations(range(4)))
    truth = [list(range(4))] + [rng.choice(perms) for _ in cats]  # position -> which value; row 0: the names by flat
    truth[0] = list(rng.choice(perms))
    space = list(itertools.product(perms, repeat=4))

    def where(w, cat, v):
        return w[cat].index(v)

    def holds(c, w):
        kind, a, av, b, bv = c
        pa, pb = where(w, a, av), where(w, b, bv)
        return [pa == pb, pa != pb, abs(pa - pb) == 1, pa < pb, pa == pb - 1][kind]
    pool = []
    for kind in range(5):
        for a, b in itertools.combinations_with_replacement(range(4), 2):
            for av, bv in itertools.product(range(4), repeat=2):
                if (a, av) != (b, bv) and not (a == b and kind < 2):
                    pool.append((kind, a, av, b, bv))
    pool = [c for c in pool if holds(c, truth)]
    rng.shuffle(pool)
    pool.sort(key=lambda c: c[0] == 0)  # direct facts last, so few are used
    left, chosen = space, []
    for c in pool:
        now = [w for w in left if holds(c, w)]
        if len(now) < len(left) * (0.8 if len(left) > 50 else 1.0):
            left, chosen = now, chosen + [c]
        if len(left) == 1:
            break
    assert len(left) == 1

    def name(cat, v):
        if cat == 0:
            return who[v]
        verb, vals = cats[cat - 1]
        return f'the one who {verb} {vals[v]}'

    def words(c):
        kind, a, av, b, bv = c
        A, B = name(a, av), name(b, bv)
        s = [f'{A} is {B}.', f'{A} is not {B}.', f'{A} lives directly next to {B}.', f'{A} lives somewhere to the left of {B}.', f'{A} lives immediately to the left of {B}.'][kind]
        return s[0].upper() + s[1:]
    return who, cats, truth, [words(c) for c in chosen], holds, chosen, perms


def deduction(rng, attr):
    who, cats, truth, clues, *_ = zebra(rng, attr)
    verb, vals = cats[attr]
    target = rng.randrange(4)
    pos = truth[attr + 1].index(target)
    person = who[truth[0][pos]]
    intro = f'Four neighbours, {", ".join(who)}, live in four flats in a row, numbered 1 to 4 from left to right. Each drinks one of: {", ".join(cats[0][1])}. Each keeps one of: {", ".join(cats[1][1])}. Each plays one of: {", ".join(cats[2][1])}. No two share anything.\n'
    ask_ = {0: f'Who drinks {vals[target]}, and in which flat number?', 1: f'Who keeps {vals[target]}, and in which flat number?', 2: f'Who plays {vals[target]}, and in which flat number?'}[attr]
    return (intro + '\n'.join('- ' + c for c in clues) + '\n' + ask_, {'t': 'list', 'items': [[person.lower()], [str(pos + 1)]], 'ordered': True})


for _i, _attr in enumerate((0, 1, 2)):
    item(f'dd-flats{_i + 1}', 'deduce', 'a half-finished grid', 'the name and the flat number, comma-separated', 'hard', _i == 0)(functools.partial(deduction, attr=_attr))


@item('dd-shifts', 'deduce', 'an order that breaks one rule', 'the names from Monday to Saturday, comma-separated')
def shifts(rng):
    who = rng.sample(NAMES, 6)
    truth, clues = unique_order(rng, who)
    order = sorted(range(6), key=lambda i: truth[i])
    clues = [c.replace('finished somewhere ahead of', 'has an earlier day than').replace('runner(s) finished between', 'shift(s) lie between').replace('finished exactly', 'works exactly').replace('place(s) ahead of', 'day(s) before').replace('did not finish directly one after the other', 'do not work on consecutive days').replace('was neither first nor last', 'works neither on Monday nor on Saturday') for c in clues]
    return (f'Six people, {", ".join(who)}, each take exactly one night shift from Monday to Saturday, one per night.\n' + '\n'.join('- ' + c for c in clues) + '\nWho works on which night?', {'t': 'list', 'items': [[who[i].lower()] for i in order], 'ordered': True})


# ---- space

DIRS = ['north', 'east', 'south', 'west']


def signed(v):
    return f'-{-v}' if v < 0 else f'(?<!-){v}'


@item('sp-walk', 'space', 'left and right mixed up while facing south', 'the direction you face and then your distance in steps east and north of the start, as "facing, east, north" with negative numbers for west and south', 'medium', True)
def walk(rng):
    x = y = 0
    d = rng.randrange(4)
    start = DIRS[d]
    says = []
    for _ in range(9):
        turn = rng.choice(['turn left', 'turn right', 'turn around', 'go on in the same direction', 'turn left', 'turn right'])
        d = (d + {'turn left': 3, 'turn right': 1, 'turn around': 2}.get(turn, 0)) % 4
        n, back = rng.randint(2, 9), rng.random() < 0.25
        sx, sy = [(0, 1), (1, 0), (0, -1), (-1, 0)][d]
        x, y = x + (-n if back else n) * sx, y + (-n if back else n) * sy
        says.append(f'{turn}, then walk {n} steps {"backwards (still facing the same way)" if back else "forwards"}')
    return (f'You stand facing {start}. Then:\n' + '\n'.join(f'{i + 1}. {s[0].upper() + s[1:]}.' for i, s in enumerate(says)) + '\nWhich way do you face at the end, and how far east and north of the start are you?', {'t': 'list', 'items': [[DIRS[d]], [signed(x)], [signed(y)]], 'ordered': True})


def roll(die, way):
    """die: (top, bottom, north, south, east, west)"""
    t, b, n, s, e, w = die
    return {'north': (s, n, t, b, e, w), 'south': (n, s, b, t, e, w), 'east': (w, e, n, s, t, b), 'west': (e, w, n, s, b, t)}[way]


@item('sp-die', 'space', 'one roll taken the wrong way round', 'the number on top')
def die(rng):
    d = (1, 6, 2, 5, 3, 4)
    moves = [rng.choice(DIRS) for _ in range(10)]
    for m in moves:
        d = roll(d, m)
    return (f'A standard die (opposite faces add to 7) lies on a table with 1 on top, 2 facing north and 3 facing east. It is tipped over one edge at a time, in these directions: {", ".join(moves)}. Which number is on top at the end?', num(d[0]))


def unfold(w, h, folds, punched):
    """Holes in the sheet: folds are (side, k), punched are (column, row) of the packet, from its top left."""
    layers = {(x, y): 1 for x in range(w) for y in range(h)}
    for side, k in folds:
        ax = 0 if side in ('left', 'right') else 1
        lo, hi = min(c[ax] for c in layers), max(c[ax] for c in layers)
        new = {}
        for c, n in layers.items():
            v = c[ax]
            if side in ('left', 'top') and v < lo + k:
                v = 2 * (lo + k) - 1 - v
            elif side in ('right', 'bottom') and v > hi - k:
                v = 2 * (hi - k) + 1 - v
            key = (v, c[1]) if ax == 0 else (c[0], v)
            new[key] = new.get(key, 0) + n
        layers = new
    x0, y0 = min(c[0] for c in layers), min(c[1] for c in layers)
    return sum(layers[x0 + x, y0 + y] for x, y in punched), max(c[0] for c in layers) - x0 + 1, max(c[1] for c in layers) - y0 + 1


@item('sp-fold', 'space', 'the same number of layers everywhere', 'the number of holes', 'hard', True)
def fold(rng):
    while True:
        w, h = 12, 10
        folds, cw, ch = [], w, h
        for _ in range(4):
            side = rng.choice(['left', 'right', 'top', 'bottom'])
            size = cw if side in ('left', 'right') else ch
            k = rng.randint(max(1, size // 4), size // 2)
            folds.append((side, k))
            cw, ch = (cw - k, ch) if side in ('left', 'right') else (cw, ch - k)
        punched = rng.sample([(x, y) for x in range(cw) for y in range(ch)], min(3, cw * ch))
        counts = [unfold(w, h, folds, [p])[0] for p in punched]
        if len(punched) == 3 and len(set(counts)) == 3:
            break
    holes = unfold(w, h, folds, punched)[0]
    part = {'left': 'columns at the left edge', 'right': 'columns at the right edge', 'top': 'rows at the top edge', 'bottom': 'rows at the bottom edge'}
    steps = '\n'.join(f'{i + 1}. Take the {k} {part[s]} of the packet and fold them over onto the rest.' for i, (s, k) in enumerate(folds))
    at = ', '.join(f'(column {x + 1}, row {y + 1})' for x, y in punched)
    return (f'A sheet of squared paper is {w} squares wide and {h} squares high. It is folded along grid lines, one fold after the other, always seen from above and never turned:\n{steps}\nColumns are now counted from the left and rows from the top of the final packet. A hole is punched through all layers in these squares of the packet: {at}. How many holes does the sheet have when unfolded?', num(holes))


@item('sp-mirror', 'space', 'the time read straight off the mirror', 'the time as H:MM', 'medium')
def mirror(rng):
    h, m, later = rng.randint(1, 11), rng.choice([5, 10, 20, 25, 35, 40, 50, 55]), rng.choice([95, 140, 200, 275])
    real = (720 - (h * 60 + m)) % 720
    end = (real + later) % 720
    return (f'You see an ordinary clock with hands, without numbers, in a mirror. What you see in the mirror looks exactly like {h}:{m:02}. What does the clock really show {later} minutes after that moment?', {'t': 'time', 'v': f'{end // 60 or 12}:{end % 60:02}', 'h12': True})


@item('sp-turns', 'space', 'the two turns applied in the wrong order', 'the letter at the top left after the steps')
def turns(rng):
    letters = rng.sample('BDFGHKMNPRSTVWXZ', 9)
    g = [letters[0:3], letters[3:6], letters[6:9]]
    steps = []
    for _ in range(6):
        k = rng.choice(['r', 'l', 'h', 'v', 'd', 'row'])
        if k == 'r':
            g, s = [list(x) for x in zip(*g[::-1])], 'turn the whole square a quarter turn clockwise'
        elif k == 'l':
            g, s = [list(x) for x in zip(*g)][::-1], 'turn the whole square a quarter turn anticlockwise'
        elif k == 'h':
            g, s = [r[::-1] for r in g], 'mirror it left to right'
        elif k == 'v':
            g, s = g[::-1], 'mirror it top to bottom'
        elif k == 'd':
            g, s = [list(x) for x in zip(*g)], 'mirror it along the diagonal from top left to bottom right'
        else:
            i = rng.randrange(3)
            g = [r if j != i else r[1:] + r[:1] for j, r in enumerate(g)]
            s = f'move the letters of row {i + 1} (counted from the top) one place to the left, the first one going to the end'
        steps.append(s)
    start = '\n'.join(' '.join(letters[i:i + 3]) for i in (0, 3, 6))
    return (f'A 3 by 3 square of letters:\n\n{start}\n\nDo these steps in order:\n' + '\n'.join(f'{i + 1}. {s}' for i, s in enumerate(steps)) + '\n\nWhich letter is now at the top left?', {'t': 'text', 'any': [g[0][0].lower()], 'max': 3})


# ---- games learned on the spot

def tally(rng, n_moves):
    """A made-up game on a line of squares with rules that interact."""
    who = rng.sample(NAMES, 2)
    size = 20
    bonus = rng.sample(range(3, 19), 6)
    springs, traps, swaps = bonus[:2], bonus[2:4], bonus[4:]
    pos, score, skip = [0, 0], [0, 0], [False, False]
    log, turn = [], 0
    for _ in range(n_moves):
        r = rng.randint(1, 6)
        log.append(r)
        i = turn % 2
        turn += 1
        if skip[i]:
            skip[i] = False
            continue
        step = r * 2 if pos[i] < pos[1 - i] and r % 2 == 1 else r
        new = pos[i] + step
        if new >= size:
            score[i] += 5
            new -= size
        if new in springs:
            new = (new + 3) % size
        if new in traps:
            skip[i] = True
        if new in swaps:
            new, pos[1 - i] = pos[1 - i], new
        if new == pos[1 - i] and new != 0:
            score[i] += 3
            pos[1 - i] = 0
        score[i] += 1 if new % 5 == 0 and new else 0
        pos[i] = new
    rules = f'''The game "Sluice", for two players, on a ring of {size} squares numbered 0 to {size - 1}. Both start on square 0 with 0 points. Players take turns; {who[0]} begins. A turn is one die roll, and then, in this order:
1. A player who must miss a turn does nothing this turn (the roll is wasted), and is free again afterwards.
2. The player moves forward by the roll. If the roll is odd and the player is on a lower-numbered square than the opponent at the start of the turn, the player moves twice the roll instead.
3. After square {size - 1} comes square 0. Passing from {size - 1} to 0, or landing on 0 that way, earns 5 points.
4. If the player now stands on square {springs[0]} or {springs[1]}, the player moves 3 further (no points for passing 0 by this).
5. If the player now stands on square {traps[0]} or {traps[1]}, the player must miss their next turn.
6. If the player now stands on square {swaps[0]} or {swaps[1]}, the two players exchange squares.
7. If both now stand on the same square other than 0, the player whose turn it is gets 3 points and the opponent goes to square 0.
8. If the player whose turn it is now stands on a square divisible by 5, other than 0, that player gets 1 point.
Squares reached by rule 4 count for rules 5 to 8. The square a player receives in an exchange does not trigger rules 4 to 6.
The rolls, in order: {", ".join(map(str, log))}.'''
    return who, rules, pos, score


for _id, _n, _what, _q in (('ru-short', 8, 'pos', True), ('ru-mid', 14, 'score', False), ('ru-long', 20, 'pos', False), ('ru-points', 24, 'score', False)):
    def _game(rng, n=_n, what=_what):
        while True:  # not an ending that can be guessed
            who, rules, pos, score = tally(rng, n)
            v = pos if what == 'pos' else score
            if v[0] != v[1] and min(v) > 0:
                break
        ask_ = 'On which square does each player stand at the end' if what == 'pos' else 'How many points does each player have at the end'
        return (f'{rules}\n{ask_}: first {who[0]}, then {who[1]}?', {'t': 'list', 'items': [[str(v[0])], [str(v[1])]], 'ordered': True})
    item(_id, 'rules', 'a rule applied out of order (usually the double move or the exchange)', 'the two numbers, comma-separated', 'medium' if _n < 10 else 'hard', _q)(_game)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
