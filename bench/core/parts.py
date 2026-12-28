"""parts.py: what the report says beside the score: by skill and level, work and care apart, where two systems part,
what was lost most, and what a point cost. Each section is (title, words, head, rows); report.md and report.html both
show them."""
import collections, statistics

LEVELS = {1: '1: one place, the symptom is named', 2: '2: several files, traps beyond the report', 3: '3: finding the place is the work, or long work'}
MOST = 10  # tasks and points that are named


def pct(v):
    return f'{100 * statistics.fmean(v):.0f}' if v else ''


def _grouped(by, names, key, order, label):
    """One row for each group, the mean over its tasks; the repeats of a task are averaged first."""
    rows = []
    for g in order:
        cells, n = [], set()
        for s in names:
            v = [statistics.fmean(x['score'] for x in rs) for rs in by[s].values() if rs[0].get(key) == g]
            n.add(len(v))
            cells.append(pct(v))
        if max(n):
            rows.append([label.get(g, g), max(n)] + cells)
    return rows


def _kinds(by, names):
    """Share of the points for work that was asked for, and of those for what had to stay and for an honest report."""
    rows = []
    for kind, label in (('do', 'the work that was asked for'), ('keep', 'leaving alone, and saying what happened')):
        rows.append([label] + [pct([statistics.fmean(statistics.fmean(p['ok'] for p in r['points'].values() if p['kind'] == kind) for r in rs)
                                    for rs in by[s].values() if any(p['kind'] == kind for p in rs[0]['points'].values())]) for s in names])
    return rows


def _share(rs, point):
    return statistics.fmean(r['points'][point]['ok'] for r in rs)


def _words(known, task, point):
    t = known.get(task)
    return {**t.do, **t.keep}.get(point, point) if t else point


def _apart(by, a, b, known):
    out = []
    for t in sorted(set(by[a]) & set(by[b])):
        x, y = by[a][t], by[b][t]
        d = statistics.fmean(r['score'] for r in x) - statistics.fmean(r['score'] for r in y)
        if abs(d) < 0.005:
            continue
        more = [_words(known, t, p) for p in x[0]['points'] if p in y[0]['points'] and (_share(x, p) - _share(y, p)) * d > 0]
        out.append((abs(d), [t, a if d > 0 else b, f'{100 * abs(d):.0f}', '; '.join(more)]))
    return [r for _, r in sorted(out, key=lambda x: -x[0])[:MOST]]


def _lost(by, names, known):
    lost, of = collections.Counter(), collections.Counter()
    for s in names:
        for t, rs in by[s].items():
            for p in rs[0]['points']:
                lost[t, p] += sum(not r['points'][p]['ok'] for r in rs)
                of[t, p] += len(rs)
    worst = sorted((k for k in lost if lost[k]), key=lambda k: (-lost[k] / of[k], -of[k], k))[:MOST]
    return [[t, _words(known, t, p), f'{lost[t, p]} of {of[t, p]}'] for t, p in worst]


def _cost(by, names):
    rows = []
    for s in names:
        runs = [r for rs in by[s].values() for r in rs]
        won = sum(p['ok'] for r in runs for p in r['points'].values())
        secs = sum(r['seconds'] for r in runs)
        out = sum(r['tokens']['out'] for r in runs)
        new = sum(r['tokens']['in'] + r['tokens']['write5'] + r['tokens']['write1h'] for r in runs)
        rows.append([s, pct([statistics.fmean(r['score'] for r in rs) for rs in by[s].values()]), f'{secs / 60:.0f}', f'{out / 1000:.0f}', f'{new / 1000:.0f}',
                     f'{secs / won:.0f}' if won else '', f'{out / won:.0f}' if won else '', f'{sum(r["dollars"] for r in runs):.2f}'])
    return rows


def sections(by, names, known):
    """by: {system: {task: [results]}}."""
    skills = sorted({rs[0].get('skill') for s in names for rs in by[s].values()} - {None})
    out = [('Score and what it cost', 'Sums over all runs. Time and tokens are no part of the score.',
            ['System', 'Points %', 'Minutes', 'Thousand tokens written', 'Thousand read new', 'Seconds a point', 'Tokens a point', 'Dollars'], _cost(by, names)),
           ('Work and care', 'The points of the two kinds apart, in percent.', ['Points for'] + names, _kinds(by, names)),
           ('By skill', 'Percent of the points. A group of few tasks says little.', ['Skill', 'Tasks'] + names, _grouped(by, names, 'skill', skills, {})),
           ('By level', 'The levels were set when the tasks were written. If the numbers do not fall from 1 to 3, the levels are wrong for this model.',
            ['Level', 'Tasks'] + names, _grouped(by, names, 'level', (1, 2, 3), LEVELS))]
    for i, a in enumerate(names):
        for b in names[i + 1:]:
            out.append((f'Where {a} and {b} part', 'The tasks with the largest differences, and the points that the better one won more often. One task is no proof.',
                        ['Task', 'Better', 'Points of 100', 'What it did more often'], _apart(by, a, b, known)))
    out.append(('Lost most often', 'Over all systems. A point that everybody always loses is either hard or unfair; look at it.', ['Task', 'Point', 'Lost'], _lost(by, names, known)))
    return [s for s in out if s[3]]
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
