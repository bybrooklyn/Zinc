"""A made-up land, anew from each seed: its tongue, calendar, money, map, laws of nature and customs, written out as a
gazetteer of some fifteen pages. Every answer is computed from the same tables the text is written from."""
import itertools, math
from fractions import Fraction

ITEMS = {}
END = '\n\nFinish with a last line in the form "Answer: ..." with {}.'
CONS, VOW = 'b d f g h k l m n p r s t v z'.split(), 'a e i o u'.split()
ORD = lambda n: f'{n}{"th" if 10 < n % 100 < 14 else {1: "st", 2: "nd", 3: "rd"}.get(n % 10, "th")}'

NOUNS = ['fisher', 'trader', 'child', 'mule', 'boat', 'lamp', 'bell', 'loaf', 'rope', 'door', 'goat', 'singer', 'jar', 'miller']
VERBS = [('see', 'sees', 'saw'), ('carry', 'carries', 'carried'), ('find', 'finds', 'found'), ('buy', 'buys', 'bought'), ('call', 'calls', 'called'), ('follow', 'follows', 'followed'), ('paint', 'paints', 'painted'), ('wash', 'washes', 'washed')]
ADJS = ['old', 'green', 'small', 'heavy', 'quiet', 'bright', 'broken', 'warm']
GOODS = ['salt', 'amber', 'wool', 'dried fish', 'lamp oil']


class World:
    def __init__(self, rng):
        self.rng = rng
        used = set()

        def word(n=None, end=''):
            while True:
                w = ''.join(rng.choice(CONS) + rng.choice(VOW) for _ in range(n or rng.choice([2, 2, 3])))
                w += end or rng.choice(['', '', 'n', 'r', 'l', 's'])
                if w not in used and not any(w.startswith(u) or u.startswith(w) for u in used):
                    used.add(w)
                    return w
        self.word = word
        name = lambda: word(2).capitalize()
        self.land = name()
        self.towns = [name() for _ in range(7)]
        self.months = [name() for _ in range(rng.choice([9, 10]))]
        self.mdays = rng.choice([24, 28, 32])
        self.week = [name() for _ in range(rng.choice([6, 7, 8]))]
        self.rest = rng.randrange(len(self.week))
        self.fest_after = rng.randrange(2, len(self.months) - 2)
        self.fest_days = rng.choice([4, 5])
        self.fest = name()
        self.coins = [name() for _ in range(3)]  # large, middle, small
        self.r1, self.r2 = rng.choice([5, 7, 9]), rng.choice([8, 12, 16])
        # the tongue
        self.order = rng.choice(['VSO', 'SOV', 'OVS'])
        self.adj_after = rng.random() < 0.5
        self.plural = word(1, rng.choice(['n', 'k', 'm']))[-3:]
        self.link = rng.choice(['r', 'h', 'v'])
        self.obj = rng.choice(['et', 'ak', 'os', 'um'])
        self.past = word(1)
        self.neg = word(1)
        self.q = word(1)
        self.neg_first = rng.random() < 0.5  # "not" before "past", or after it
        self.nouns = {n: word() for n in NOUNS}
        self.verbs = {v[0]: word() for v in VERBS}
        self.adjs = {a: word() for a in ADJS}
        self.greet = {r: word().capitalize() for r in ('lower', 'equal', 'higher')}
        # roads
        t = self.towns
        self.legs = {}
        ring = rng.sample(t, len(t))
        pairs = [tuple(sorted((ring[i], ring[(i + 1) % 7]))) for i in range(7)]
        others = [p for p in itertools.combinations(sorted(t), 2) if p not in pairs]
        pairs += rng.sample(others, 4)
        kinds = ['road'] * 6 + ['river'] * 3 + ['pass'] * 2
        rng.shuffle(kinds)
        for p, k in zip(pairs, kinds):
            self.legs[p] = (k, rng.randrange(20, 100, 4))
        self.speed = {'mule': {'road': rng.choice([20, 24]), 'river': 0, 'pass': rng.choice([10, 12])}, 'barge': {'river': rng.choice([32, 40])}}
        self.closed = sorted(rng.sample(range(len(self.months)), 3))  # months the passes are shut
        self.still = rng.choice([m for m in range(len(self.months)) if m not in self.closed])
        self.load = rng.choice([6, 8])  # bales a mule bears
        self.toll = {x: rng.randint(1, 6) for x in t}  # small coins for each bale entering
        self.duty = {g: rng.choice([8, 10, 12, 20]) for g in GOODS}  # one part in N of the sale, to the town
        self.price = {x: {g: rng.randrange(3, 40) * self.r2 for g in GOODS} for x in t}
        self.free_town = rng.choice(t)
        self.gift = rng.randint(2, 4)

    # ---- time

    def day_no(self, month, day):
        """Day of the year from 0; the festival days lie between two months."""
        n = month * self.mdays + day - 1
        return n + (self.fest_days if month > self.fest_after else 0)

    def date_of(self, n):
        for m in range(len(self.months)):
            if 0 <= n - self.day_no(m, 1) < self.mdays:
                return m, n - self.day_no(m, 1) + 1
        return None, n - self.day_no(self.fest_after, self.mdays)  # a festival day

    def weekday(self, n):
        """Festival days have no weekday and the week does not move on during them. Day 0 is the first weekday."""
        m, d = self.date_of(n)
        if m is None:
            return None
        return (m * self.mdays + d - 1) % len(self.week)

    def name_date(self, n):
        m, d = self.date_of(n)
        return f'the {ORD(d)} of {self.months[m]}' if m is not None else f'day {d} of the {self.fest} feast'

    # ---- money

    def coins_of(self, small):
        a, rest = divmod(small, self.r1 * self.r2)
        b, c = divmod(rest, self.r2)
        return [a, b, c]

    def money(self, small):
        parts = [f'{n} {name}' for n, name in zip(self.coins_of(small), self.coins) if n]
        return ' and '.join(parts) or '0'

    # ---- tongue

    def noun(self, n, many=False, obj=False):
        w = self.nouns[n]
        if many:
            w += (self.link if w[-1] in 'aeiou' else '') + self.plural
        if obj:
            w += (self.link if w[-1] in 'aeiou' else '') + self.obj
        return w

    def phrase(self, adj, n, many, obj):
        parts = [self.noun(n, many, obj)]
        if adj:
            parts = parts + [self.adjs[adj]] if self.adj_after else [self.adjs[adj]] + parts
        return ' '.join(parts)

    def sentence(self, s, v, o, past=False, neg=False, question=False):
        """s, o = (adjective or None, noun, plural)."""
        verb = [self.verbs[v]]
        pre = ([self.neg] if neg else []) + ([self.past] if past else [])
        if not self.neg_first:
            pre.reverse()
        verb = ' '.join(pre + verb)
        S, O = self.phrase(*s, False), self.phrase(*o, True)
        out = ' '.join({'S': S, 'V': verb, 'O': O}[k] for k in self.order)
        return (out + ' ' + self.q + '?') if question else out + '.'

    # ---- travel

    def journey(self, start_day, a, b):
        """(arrival day, path) for a mule train: nobody travels on the rest day or during the feast; a leg over a pass
        may not be travelled on any day of a closed month; a river leg is by barge, which does not move in the still month."""
        best = None

        def go(at, day, path):
            nonlocal best
            if best and day >= best[0]:
                return
            if at == b:
                best = (day, path)
                return
            for (x, y), (kind, dist) in self.legs.items():
                nxt = y if x == at else x if y == at else None
                if not nxt or nxt in path:
                    continue
                left, d = math.ceil(dist / (self.speed['barge']['river'] if kind == 'river' else self.speed['mule'][kind])), day
                while left and d < start_day + 3 * self.day_no(len(self.months) - 1, self.mdays):
                    m, _ = self.date_of(d % (self.day_no(len(self.months) - 1, self.mdays) + 1))
                    wd = self.weekday(d % (self.day_no(len(self.months) - 1, self.mdays) + 1))
                    if m is not None and wd != self.rest and not (kind == 'pass' and m in self.closed) and not (kind == 'river' and m == self.still):
                        left -= 1
                    d += 1
                if not left:
                    go(nxt, d, path + [nxt])
        go(a, start_day, [a])
        return best

    # ---- the book

    def lore(self, n):
        rng, t = self.rng, self.towns
        who = ['the old women', 'ferrymen', 'children', 'the mule drivers', 'bakers', 'the bell ringers', 'scribes', 'shepherds']
        habit = ['hang blue cloth from their windows', 'argue about the right way to salt a soup', 'tell of a heron that could count', 'whitewash their doorsteps', 'keep a second kettle for strangers', 'sing while mending nets', 'bury a clay cup under a new hearth', 'refuse to whistle indoors', 'collect smooth stones from the fords', 'bake flat bread with fennel']
        when = ['when the evenings grow long', 'after a birth', 'whenever the wind turns east', 'in most households', 'as their grandparents did', 'though few remember why', 'to the amusement of visitors', 'before a wedding']
        sight = ['a leaning watchtower', 'a well with green water', 'three lime trees', 'a market hall with a slate roof', 'a stone bench worn hollow', 'a painted gate', 'an orchard of bitter pears', 'a row of tanners\' sheds']
        out = []
        for _ in range(n):
            x = rng.choice(t)
            out.append(f'In {x} {rng.choice(who)} {rng.choice(habit)} {rng.choice(when)}. Travellers remark on {rng.choice(sight)} near the eastern end of the town. {rng.choice(who).capitalize()} of {rng.choice(t)} are said to {rng.choice(habit)} {rng.choice(when)}, which people in {x} find hard to believe. There is also {rng.choice(sight)}, about which nothing certain is known.')
        return out

    def book(self, extra=()):
        W = self.week
        c1, c2, c3 = self.coins
        feast_prev = self.months[self.fest_after]
        ch = []

        def chapter(title, rules, lore=6):
            paras = rules + self.lore(lore)
            if lore:
                at = sorted(self.rng.sample(range(len(paras)), len(rules)))
                r, l = iter(rules), iter(paras[len(rules):])
                paras = [next(r) if i in at else next(l) for i in range(len(paras))]
            ch.append(f'## {title}\n\n' + '\n\n'.join(paras))
        chapter(f'The land of {self.land}', [f'{self.land} has seven towns: {", ".join(self.towns)}.'], 8)
        chapter('The reckoning of days', [
            f'The year has {len(self.months)} months, each of {self.mdays} days. In order they are: {", ".join(self.months)}.',
            f'The week has {len(W)} days, in this order: {", ".join(W)}. The first day of the year, the 1st of {self.months[0]}, is always a {W[0]}.',
            f'Between the end of {feast_prev} and the start of {self.months[self.fest_after + 1]} come the {self.fest_days} days of the {self.fest} feast. They belong to no month and have no weekday: the week stands still and goes on where it left off.',
            f'{W[self.rest]} is the day of rest.'])
        chapter('Coin', [f'Three coins are struck. One {c1} is worth {self.r1} {c2}, and one {c2} is worth {self.r2} {c3}. Sums are spoken with as many large coins as they allow.'])
        chapter('The laws of things', [
            f'Some things are true in {self.land} that are not true elsewhere, and no skill changes them.',
            f'In the month of {self.months[self.still]} all rivers stand still as glass: no vessel moves on them, though one may look at them.',
            'Amber cannot bear running water. Taken along a river way or over any river, by barge or by bridge, even hidden in a pocket, it crumbles to common sand.',
            'A lamp filled with lamp oil gives no light within sight of the sea; only towns named as inland may rely on it.',
            f'No bell sounds on a {W[self.rest]}, however hard it is struck.'])
        rows = [f'- {a} to {b}: {dist} leagues, {"by river" if kind == "river" else "over a mountain pass" if kind == "pass" else "by road"}' for (a, b), (kind, dist) in sorted(self.legs.items())]
        chapter('Roads and water', [
            'The ways between the towns, each usable in both directions:\n' + '\n'.join(rows),
            f'A mule train makes {self.speed["mule"]["road"]} leagues a day by road and {self.speed["mule"]["pass"]} over a pass. River ways are travelled by barge, mules and all, {self.speed["barge"]["river"]} leagues a day.',
            'A way is always travelled in whole days: a train that arrives during a day stays the night, and sets out on the next way the following morning at the earliest.',
            f'Nobody travels on the day of rest or during the {self.fest} feast; a journey under way pauses and goes on afterwards.',
            f'The passes are shut during {", ".join(self.months[m] for m in self.closed)}: nobody is on a pass on any day of those months. A train already on a pass waits there.',
            f'In the month when the rivers stand still, barges wait where they are.'], 4)
        tolls = '\n'.join(f'- {x}: {self.toll[x]} {c3}' for x in self.towns)
        duty = ', '.join(f'{g} one part in {n}' for g, n in self.duty.items())
        chapter('Trade, toll and duty', [
            f'A mule bears at most {self.load} bales.',
            f'On entering a town with goods to sell, the trader pays a toll for every bale:\n{tolls}',
            f'On selling, the trader gives the town a part of the price received, the duty: {duty}. Duty is reckoned on the whole sale and rounded down to a whole {c3}.',
            f'{self.free_town} is a free town: it takes its tolls, but no duty.'])
        prices = '\n'.join(f'- {x}: ' + ', '.join(f'{g} {self.money(p)}' for g, p in self.price[x].items()) for x in self.towns)
        chapter('Prices of a bale this year', [prices + '\n\nTowns buy and sell at these prices.'], 3)
        chapter('Manners', [
            f'On meeting, one greets a person of lower standing with "{self.greet["lower"]}", an equal with "{self.greet["equal"]}", and a person of higher standing with "{self.greet["higher"]}". Standing goes by age, except that a miller of any age stands above everyone but other millers, and a host always treats a guest in the house as a person of higher standing, whatever the age.',
            f'A visitor brings loaves: {self.gift} for an equal, twice as many for a person of higher standing, one fewer than for an equal for a person of lower standing. On the day of rest one brings none, since no oven is lit.'])
        S = {'VSO': 'first the verb, then who does it, then what it is done to', 'SOV': 'first who does it, then what it is done to, and the verb last', 'OVS': 'first what it is done to, then the verb, and last who does it'}[self.order]
        neg_past = f'{self.neg} {self.past}' if self.neg_first else f'{self.past} {self.neg}'
        chapter(f'The tongue of {self.land}: how sentences are built', [
            f'A plain sentence has {S}. There is no word for "the" or "a".',
            f'A describing word comes {"after" if self.adj_after else "before"} the noun it describes.',
            f'More than one of a thing is shown by the ending -{self.plural} on the noun. Describing words never change.',
            f'The noun to which the action is done takes the ending -{self.obj}. It comes after the ending for more than one.',
            f'Where an ending would follow a vowel, the sound "{self.link}" is put between.',
            f'The past is shown by the little word "{self.past}" before the verb, and denial by "{self.neg}" before the verb; when both are needed they stand in the order "{neg_past}". The verb itself never changes.',
            f'A question is a plain sentence with "{self.q}" added at the end.'], 0)
        words = [f'- {w}: {e}' for e, w in list(self.nouns.items()) + list(self.adjs.items())] + [f'- {w}: to {e}' for e, w in self.verbs.items()]
        chapter('Word list', ['\n'.join(sorted(words))], 0)
        chapter('From the chronicles', self.lore(10) + list(extra), 0)
        return f'# A gazetteer of {self.land}\n\n' + '\n\n'.join(ch)


def item(id, how, wrong, level='hard', quick=False):
    def deco(fn):
        ITEMS[id] = {'group': 'world', 'wrong': wrong, 'level': level, 'quick': quick}
        MAKE[id] = (fn, how)
        return fn
    return deco


MAKE = {}


def make(id, rng):
    fn, how = MAKE[id]
    w = World(rng)
    ask, spec = fn(w)[:2]
    return {'q': f'What follows describes an invented land. Answer from this text alone; the world there may work differently from ours.\n\n{w.book()}\n\n---\n\nQuestion: {ask}' + END.format(how), 'spec': spec}


def num(v):
    return {'t': 'num', 'v': v}


def word_(s):
    return {'t': 'text', 'any': [s.lower()]}


def year_len(w):
    return w.day_no(len(w.months) - 1, w.mdays) + 1


def some_date(w, lo=0, hi=None):
    while True:
        n = w.rng.randrange(lo, hi or year_len(w))
        if w.date_of(n)[0] is not None:
            return n


# ---- looking up

@item('wo-toll', 'the number', 'a price or toll of another town', 'easy', True)
def look_toll(w):
    a, b = w.rng.sample(w.towns, 2)
    return f'How many {w.coins[2]} of toll does a trader pay on entering {a} with 3 bales and later {b} with 2 bales, together?', num(3 * w.toll[a] + 2 * w.toll[b])


@item('wo-coin', 'the three numbers of coins, large, middle, small, comma-separated', 'coins not carried over', 'medium')
def coins(w):
    big = w.r1 * w.r2
    xs = [w.rng.randrange(big, 4 * big) for _ in range(3)]
    have = w.rng.randrange(14 * big, 18 * big)
    left = w.coins_of(have - sum(xs))
    return (f'You have {w.money(have)}. You spend {", then ".join(w.money(x) for x in xs)}. What do you have left, in {w.coins[0]}, {w.coins[1]} and {w.coins[2]}?', {'t': 'list', 'items': [[str(v)] for v in left], 'ordered': True})


@item('wo-weekday', 'the name of the weekday', 'counting the feast days into the week', 'medium', True)
def weekday(w):
    after = w.day_no(w.fest_after + 1, 1)
    n = some_date(w, after)
    return f'On which weekday does {w.name_date(n)} fall?', word_(w.week[w.weekday(n)])


@item('wo-count', 'the number', 'the feast days forgotten')
def between(w):
    a = some_date(w, 0, w.day_no(w.fest_after, 1))
    b = some_date(w, w.day_no(w.fest_after + 2, 1))
    want = sum(w.weekday(n) == w.rest for n in range(a, b + 1) if w.date_of(n)[0] is not None)
    return f'How many days of rest are there from {w.name_date(a)} to {w.name_date(b)}, both counted?', num(want)


@item('wo-after', 'the day and the month, as "12 Name"', 'the feast or the rest days counted wrongly')
def later(w):
    a = some_date(w, w.day_no(w.fest_after, 1), w.day_no(w.fest_after, w.mdays))
    k = w.rng.randint(12, 30)
    n, left = a, k
    while left:
        n += 1
        if w.date_of(n)[0] is not None and w.weekday(n) != w.rest:
            left -= 1
    m, d = w.date_of(n)
    return (f'A debt falls due on the {ORD(k)} working day after {w.name_date(a)}. Working days are all days with a weekday other than the day of rest. On what date is it due?',
            {'t': 'text', 'any': [rf'{d}(?:st|nd|rd|th)?(?: of)? {w.months[m].lower()}', rf'{w.months[m].lower()} {d}(?:st|nd|rd|th)?']})


# ---- the tongue

def np(w, many_ok=True):
    r = w.rng
    return (r.choice([None, r.choice(ADJS)]), r.choice(NOUNS), many_ok and r.random() < 0.6)


def english(adj, n, many):
    plural = {'child': 'children', 'loaf': 'loaves', 'fisher': 'fishers'}.get(n, n + 's')
    return (adj + ' ' if adj else '') + (plural if many else n)


def plural_re(n, many):
    return {'child': ('children', 'child'), 'loaf': ('loaves', 'loaf')}.get(n, (n + 's', n))[0 if many else 1] + (r'(?![a-z])')


@item('wo-read', 'your translation on that line', 'subject and object exchanged, or a number or tense missed', 'medium', True)
def to_english(w):
    r = w.rng
    s, o = np(w), np(w)
    while s[1] == o[1]:
        o = np(w)
    v = r.choice(VERBS)
    neg = r.random() < 0.7
    text = w.sentence(s, v[0], o, past=True, neg=neg)
    part = lambda p: (p[0] + r'[ ,]+(?:[a-z]+ )?' if p[0] else '') + plural_re(p[1], p[2])
    verb = rf'(?:(?:did not|didn\'t|never) {v[0]}|(?:have|has|had) (?:not|never) (?:{v[2]}|seen))' if neg else rf'(?:{v[2]}|did {v[0]}|has {v[2]}|have {v[2]})'
    passive = rf'{part(o)}.*(?:was|were|has been|have been){" not" if neg else ""} (?:{v[2]}|seen) by .*{part(s)}'
    spec = {'t': 'rules', 'on': 'answer', 'must': [[part(s) + r'.*(?<![a-z])' + verb + r'(?![a-z]).*' + part(o), passive]], 'not': [] if neg else [r"\bnot\b|n't"]}
    return f'Translate into English: "{text}"', spec


def from_english(w, past, neg, question):
    r = w.rng
    s, o = np(w), np(w)
    while s[1] == o[1]:
        o = np(w)
    s = (s[0] or r.choice(ADJS), s[1], True)
    v = r.choice(VERBS)
    subj, obj = english(*s), english(*o)
    obj = obj if o[2] else ('an ' if obj[0] in 'aeiou' else 'a ') + obj
    if question:
        eng = f'Did the {subj} {"not " if neg else ""}{v[0]} {obj}?'
    else:
        eng = f'The {subj} {"did not " + v[0] if neg else v[2] if past else v[0]} {obj}.'
    return f'Translate into the tongue of {w.land}: "{eng}" Use only words and rules from the text.', {'t': 'exact', 'any': [w.sentence(s, v[0], o, past, neg, question)]}


@item('wo-say-past', 'your translation on that line', 'the order of the two little words, or a missing linking sound')
def say_past(w):
    return from_english(w, True, True, False)


@item('wo-say-question', 'your translation on that line', 'word order as in English, or an ending left out')
def say_question(w):
    return from_english(w, True, w.rng.random() < 0.5, True)


@item('wo-forms', 'the two words, comma-separated', 'the linking sound forgotten or used after a consonant')
def forms(w):
    vow = [n for n in NOUNS if w.nouns[n][-1] in 'aeiou']
    con = [n for n in NOUNS if n not in vow]
    a, b = w.rng.choice(vow or NOUNS), w.rng.choice(con or NOUNS)
    want = [w.noun(a, True, True), w.noun(b, False, True)]
    return (f'Give the form of the word for "{a}" when several of them are what something is done to, and the form of the word for "{b}" when a single one is what something is done to.', {'t': 'list', 'items': [[x] for x in want], 'ordered': True})


@item('wo-who', 'the English noun', 'the one the action was done to', 'medium')
def who(w):
    s, o = (None, w.rng.choice(NOUNS[:6]), False), (None, w.rng.choice(NOUNS[6:]), True)
    v = w.rng.choice(VERBS)
    return f'In the sentence "{w.sentence(s, v[0], o, past=True)}", who or what did the action? Answer with the English noun.', word_(s[1])


# ---- journeys

def trip(w, want_pass=False):
    r = w.rng
    for _ in range(400):
        a, b = r.sample(w.towns, 2)
        n = some_date(w)
        got = w.journey(n, a, b)
        if got and len(got[1]) >= 3 and got[0] - n <= 40 and w.date_of((got[0] - 1) % year_len(w))[0] is not None:
            naive = sum(math.ceil(w.legs[tuple(sorted(p))][1] / (w.speed['barge']['river'] if w.legs[tuple(sorted(p))][0] == 'river' else w.speed['mule'][w.legs[tuple(sorted(p))][0]])) for p in zip(got[1], got[1][1:]))
            if got[0] - n > naive:  # something on the way makes it wait
                return a, b, n, got
    return a, b, n, w.journey(n, a, b)


@item('wo-arrive', 'the day and the month, as "12 Name"', 'a day of rest, a shut pass or the still rivers overlooked')
def arrive(w):
    a, b, n, (end, path) = trip(w)
    m, d = w.date_of((end - 1) % year_len(w))
    return (f'A mule train leaves {a} on the morning of {w.name_date(n)}. What is the earliest date on which it can reach {b}? (It reaches a town in the evening of its last travelling day.)',
            {'t': 'text', 'any': [rf'{d}(?:st|nd|rd|th)?(?: of)? {w.months[m].lower()}', rf'{w.months[m].lower()} {d}(?:st|nd|rd|th)?']})


@item('wo-days', 'the number of days', 'travelling days alone, without the waiting')
def days(w):
    a, b, n, (end, path) = trip(w)
    return f'A mule train leaves {a} on the morning of {w.name_date(n)} and takes the quickest way to {b}. After how many days, counting the day it leaves and the day it arrives and every day of waiting, is it there?', num(end - n)


@item('wo-amber', 'the towns in order from start to goal, comma-separated', 'a way that crosses a river')
def amber(w):
    r = w.rng
    dry = [(p, v) for p, v in w.legs.items() if v[0] != 'river']
    for _ in range(300):
        a, b = r.sample(w.towns, 2)

        def best(legs):
            found = []

            def go(at, total, path):
                if at == b:
                    found.append((total, path))
                    return
                for (x, y), (_, dist) in legs:
                    nxt = y if x == at else x if y == at else None
                    if nxt and nxt not in path:
                        go(nxt, total + dist, path + [nxt])
            go(a, 0, [a])
            return sorted(found)
        all_, safe = best(w.legs.items()), best(dry)
        if safe and all_[0][0] < safe[0][0] and (len(safe) == 1 or safe[0][0] < safe[1][0]) and len(safe[0][1]) >= 3:
            break
    else:
        safe = best(dry) or [(0, [a, b])]
    return f'You must take a piece of amber from {a} to {b}, on foot or by barge, and have it still be amber on arrival, at a time of year when the passes are open. By which way is the distance in leagues shortest? Name the towns in order.', {'t': 'list', 'items': [[x.lower()] for x in safe[0][1]], 'ordered': True}


# ---- trade

def profit(w, g, src, dst, bales):
    sale = bales * w.price[dst][g]
    duty = 0 if dst == w.free_town else sale // w.duty[g]
    return sale - duty - bales * w.toll[dst] - bales * w.price[src][g]


@item('wo-profit', 'the profit as a number of the smallest coin', 'duty or toll forgotten, or duty charged in the free town')
def one_trade(w):
    r = w.rng
    while True:
        g = r.choice(GOODS)
        src, dst = r.sample(w.towns, 2)
        if w.price[dst][g] > w.price[src][g] * 1.3:
            break
    mules = r.randint(3, 7)
    bales = mules * w.load
    return (f'You buy as much {g} in {src} as {mules} mules can bear, take it to {dst} and sell it all there. You buy, you do not pay toll on leaving, and there are no other costs. What is your profit, counted in {w.coins[2]}?', num(profit(w, g, src, dst, bales)))


@item('wo-best', 'the good and the town, comma-separated', 'the highest selling price, without toll, duty or the river law')
def best_trade(w):
    r = w.rng
    while True:
        src = r.choice(w.towns)
        # by road or pass from here, straight
        near = [y if x == src else x for (x, y), (kind, _) in w.legs.items() if src in (x, y)]
        options = sorted(((profit(w, g, src, d, w.load), g, d) for g in GOODS for d in near if not (g == 'amber' and w.legs[tuple(sorted((src, d)))][0] == 'river')), reverse=True)
        if len(options) > 1 and options[0][0] > options[1][0] > 0:
            break
    _, g, d = options[0]
    return (f'You are in {src} with one mule and money enough. You may buy one mule load of one good, take it to a town that has a direct way from {src}, and sell it there. Seasons play no part here. Which good and which town give the largest profit?',
            {'t': 'list', 'items': [[g], [d.lower()]], 'ordered': True})


# ---- the laws

@item('wo-impossible', 'the letter', 'an account that only looks odd')
def impossible(w):
    r = w.rng
    rivers = [p for p, v in w.legs.items() if v[0] == 'river']
    roads = [p for p, v in w.legs.items() if v[0] == 'road']
    passes = [p for p, v in w.legs.items() if v[0] == 'pass']
    open_month = lambda bad: r.choice([m for m in range(len(w.months)) if m not in bad])

    def date(m, d=None):
        return f'the {ORD(d or r.randint(1, w.mdays))} of {w.months[m]}'

    def working(m, rest=False):
        return r.choice([d for d in range(1, w.mdays + 1) if (w.weekday(w.day_no(m, d)) == w.rest) == rest])

    def barge(bad):
        a, b = r.choice(rivers)
        m = w.still if bad else r.choice([(w.still + 1) % len(w.months), (w.still - 1) % len(w.months)])
        return f'On {date(m, working(m))} a barge laden with wool went from {a} to {b}.'

    def stone(bad):
        a, b = r.choice(rivers if bad else roads)
        m = open_month((w.still,))
        way = 'came by barge' if bad else 'walked'
        return f'On {date(m, working(m))} a girl {way} from {a} to {b} and there took out of her sleeve the piece of amber she had carried all the way.'

    def climb(bad):
        a, b = r.choice(passes)
        m = r.choice(w.closed) if bad else r.choice([x for x in range(len(w.months)) if x not in w.closed])
        return f'On {date(m, working(m))} a salt train was seen on the pass between {a} and {b}, moving at a good pace.'

    def bell(bad):
        m = open_month(())
        d = working(m, rest=bad)
        return f'On {date(m, d)} the great bell of {r.choice(w.towns)} was heard ringing over the roofs.'
    kinds = [barge, stone, climb, bell]
    r.shuffle(kinds)
    bad = r.randrange(4)
    texts = [k(i == bad) for i, k in enumerate(kinds)]
    listing = '\n'.join(f'{"ABCD"[i]}. {t}' for i, t in enumerate(texts))
    return f'Four accounts were copied into a chronicle. Exactly one of them cannot be true. Which?\n\n{listing}', {'t': 'text', 'any': ['abcd'[bad]], 'not': [x for i, x in enumerate('abcd') if i != bad], 'max': 6}


@item('wo-gift', 'the number of loaves and the greeting, comma-separated', 'the rank by age alone, or bread on the day of rest')
def gift(w):
    r = w.rng
    m = r.randrange(len(w.months))
    d = r.choice([d for d in range(1, w.mdays + 1) if w.weekday(w.day_no(m, d)) != w.rest])
    young, old = sorted(r.sample(range(19, 70), 2))
    return (f'On {f"the {ORD(d)} of {w.months[m]}"} a trader aged {old} goes to visit a miller aged {young} in the miller\'s house. The trader wants to do everything properly. How many loaves does the trader bring, and with which word does the trader greet the miller?',
            {'t': 'list', 'items': [[str(2 * w.gift)], [w.greet['higher'].lower()]], 'ordered': True})


@item('wo-host', 'the greeting', 'the greeting for a younger person', 'medium')
def host(w):
    r = w.rng
    young, old = sorted(r.sample(range(19, 70), 2))
    return (f'A baker aged {old} opens the door: a shepherd aged {young} has come to visit, neither of them a miller. With which word does the baker greet the shepherd?', word_(w.greet['higher']))


@item('wo-lamp', 'the letter', 'the free town or the nearest one', 'medium')
def lamp(w):
    inland = w.rng.choice(w.towns)
    others = w.rng.sample([t for t in w.towns if t != inland], 3)
    opts = others + [inland]
    w.rng.shuffle(opts)
    listing = ', '.join(f'({"ABCD"[i]}) {t}, ' + ('which lies far inland' if t == inland else 'from whose walls one sees the sea') for i, t in enumerate(opts))
    want = 'abcd'[opts.index(inland)]
    return f'A scholar wants to read at night by a lamp burning lamp oil. In which of these towns will that work: {listing}?', {'t': 'text', 'any': [want, inland.lower()], 'not': [x for x in 'abcd' if x != want], 'max': 6}


@item('wo-mules', 'the number of mules', 'one mule too few, or coins added wrongly', 'medium')
def mules(w):
    r = w.rng
    town = r.choice(w.towns)
    g = r.choice(GOODS)
    n = r.randint(3, 9) * w.load + r.randint(1, w.load - 1)
    money = n * w.price[town][g] + r.randrange(0, w.price[town][g])
    return (f'In {town} you spend {w.money(money)} on {g}, buying as many whole bales as that pays for. How many mules do you need to carry them away?', num(math.ceil(money // w.price[town][g] / w.load)))


def consistent(w):
    """What the book must keep to, whatever the seed: no word means two things, the map hangs together."""
    words = list(w.nouns.values()) + list(w.verbs.values()) + list(w.adjs.values()) + [w.past, w.neg, w.q] + towns_low(w)
    assert len(set(words)) == len(words), 'a word twice'
    seen, todo = set(), [w.towns[0]]
    while todo:
        at = todo.pop()
        seen.add(at)
        todo += [y if x == at else x for x, y in w.legs if at in (x, y) and (y if x == at else x) not in seen]
    assert len(seen) == 7, 'a town cut off'
    assert w.still not in w.closed
    assert w.r2 > 1 and all(w.date_of(w.day_no(m, d)) == (m, d) for m in range(len(w.months)) for d in (1, w.mdays))


def towns_low(w):
    return [t.lower() for t in w.towns]
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
