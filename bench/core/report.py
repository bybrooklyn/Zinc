"""report.py: report.md, report.json and report.html (page.py) from a results folder. What Zinc lost stands as plainly as what it won."""
import collections, json, os, statistics, time
from . import CANARY, answered, load, page, parts, stats, tasks as tasks_mod


def results(out):
    base, found = f'{out}/runs', []
    for s in sorted(os.listdir(base)) if os.path.isdir(base) else []:
        for t in sorted(os.listdir(f'{base}/{s}')):
            for r in sorted(os.listdir(f'{base}/{s}/{t}'), key=int):
                p = f'{base}/{s}/{t}/{r}/result.json'
                if os.path.exists(p) and answered(x := load(p)):
                    found.append(x)
    unmixed(found)
    return found


def unmixed(found):
    """Results of two versions, or of two texts of one task, are never put into one table."""
    versions = {x['bench'] for x in found}
    texts = collections.defaultdict(set)
    for x in found:
        texts[x['task']].add(x['digest'])
    changed = sorted(t for t, d in texts.items() if len(d) > 1)
    if len(versions) > 1 or changed:
        raise SystemExit('zbench: results that do not compare are in this folder: ' + (f'versions {", ".join(sorted(versions))}' if len(versions) > 1 else f'two texts of {", ".join(changed)}') + '. Take a new folder.')


def voids(out):
    d = f'{out}/void'
    every = [load(f'{d}/{n}/void.json') for n in sorted(os.listdir(d))] if os.path.isdir(d) else []
    return [v for v in every if v.get('kind') != 'no answer']


def pct(x):
    return f'{100 * x:.0f}'


def span(m):
    return f'{pct(m[0])} ({pct(m[1])} to {pct(m[2])})' if m else 'no runs'


def table(head, rows):
    return '\n'.join('| ' + ' | '.join(str(c).replace('|', '\\|') for c in r) + ' |' for r in [head, ['---'] * len(head)] + rows)


def build(out, note=''):
    res, setup = results(out), load(f'{out}/setup.json')
    if not res:
        raise SystemExit('zbench: no finished runs in ' + out)
    names = sorted({r['system'] for r in res}, key=lambda n: (not n.startswith('zinc@'), n))
    cats = [c for c in tasks_mod.CATEGORIES if any(r['category'] == c for r in res)]
    by = collections.defaultdict(lambda: collections.defaultdict(list))
    for r in res:
        by[r['system']][r['task']].append(r)
    cat = {r['task']: r['category'] for r in res}
    known = {t.id: t for t in tasks_mod.load()}

    def score(s, c=None):
        return {t: statistics.fmean(x['score'] for x in rs) for t, rs in by[s].items() if c in (None, cat[t])}

    every = {s: [x for rs in by[s].values() for x in rs] for s in names}
    private = any(r.get('private') for r in res)
    sections = parts.sections(by, names, known)
    data = {'private': private, 'sections': sections, 'canary': CANARY, 'made': time.strftime('%Y-%m-%d'), 'bench': setup['bench'], 'systems': setup['systems'], 'sessions': setup['sessions'], 'scores': {}, 'differences': [], 'lost_by_zinc': [], 'void': voids(out), 'runs': res}
    o = ['# Zinc-Bench results', '', f'Version {setup["bench"]} of the tasks, report made on {data["made"]}. {len(res)} runs, {len(cat)} tasks. What the numbers mean and what they cannot tell: bench/README.md.',
         'Zinc-Bench is written by the makers of Zinc.', '', '## What ran', '']
    if private:
        o[2:2] = ['**PRIVATE: these tasks come from private code. Do not publish or pass on this report or this folder.**', '']
    o.append(table(['System', 'Harness', 'Model', 'Engine', 'Context'], [[s, setup['systems'][s]['version'], ', '.join(filter(None, (setup['systems'][s]['model'].get(k) for k in ('id', 'file', 'about')))), setup['systems'][s]['model'].get('engine', ''), setup['systems'][s]['model']['ctx']] for s in names]))
    for m in {json.dumps(x['machine'], sort_keys=True) for x in setup['sessions']}:
        m = json.loads(m)
        o += ['', f'Machine: {m["cpu"]}, {m["threads"]} threads, {m["ram_gb"]} GB RAM, {", ".join(m["gpu"]) or "no NVIDIA card"}, {m["os"]}.']
    o += [f'Note: {x}' for x in dict.fromkeys(x['note'] for x in setup['sessions'] if x.get('note'))]

    o += ['', '## Points', '', 'Share of the points in percent, with the 95% interval over the tasks in brackets. Solved: runs with every point.', '']
    rows = []
    for s in names:
        row = [s]
        for c in cats + [None]:
            m, rs = stats.mean(list(score(s, c).values())), [r for r in every[s] if c in (None, r['category'])]
            solved = sum(r['solved'] for r in rs)
            row += [span(m), f'{solved}/{len(rs)}']
            data['scores'].setdefault(s, {})[c or 'all'] = {'points': m, 'solved': solved, 'runs': len(rs), 'tasks': len(score(s, c)), 'solved_interval': stats.wilson(solved, len(rs))}
        rows.append(row)
    o.append(table(['System'] + [x for c in cats + ['all'] for x in (c, 'solved')], rows))
    if len({frozenset(by[s]) for s in names}) > 1:
        o += ['', 'The systems did not all do the same tasks, so these numbers cannot be compared with each other. The differences below use only tasks that both did.']

    o += ['', '## Differences', '', f'In percentage points of the points won, over the tasks that both did. "Not proven": the 95% interval holds zero, or there are fewer than {stats.ENOUGH} tasks. With several comparisons one of them looks good by luck: those are held against all the others (Holm). The worst for Zinc stands first.', '']
    mine = [s for s in names if s.startswith('zinc@')] or names[:1]
    rows, runs = [], {s: {t: [x['score'] for x in rs] for t, rs in by[s].items()} for s in names}
    for a in mine:
        for b in names:
            if a == b or b in mine and names.index(b) < names.index(a):
                continue
            for c in cats + [None]:
                d = stats.difference(score(a, c), score(b, c))
                if not d:
                    continue
                turns = {x['session'] for x in every[a]} & {x['session'] for x in every[b]}
                data['differences'].append({'a': a, 'b': b, 'category': c or 'all', 'difference': d[0], 'low': d[1], 'high': d[2], 'tasks': d[3], 'proven': d[4], 'by_turns': bool(turns), 'chance': stats.chance(score(a, c), score(b, c)),
                                            'sees': None if c else stats.sees(runs[a], runs[b])})
                rows.append((d[0], [a, b, c or 'all', f'{100 * d[0]:+.0f} ({100 * d[1]:+.0f} to {100 * d[2]:+.0f})', d[3], '' if turns else ', not run by turns'], data['differences'][-1]))
    for some in ([d for d in data['differences'] if d['category'] == 'all'], [d for d in data['differences'] if d['category'] != 'all']):
        for i, p in stats.together({i: d['chance'] for i, d in enumerate(some)}).items():
            some[i]['together'] = p
    for _, row, d in rows:  # only now it is known what holds among all the comparisons
        way = 'behind' if d['difference'] < 0 else 'ahead'
        row[-1] = ('not proven', f'{way} alone, not proven among all the comparisons', way)[page.sure(d)] + row[-1]
    o.append(table(['System', 'Against', 'Category', 'Difference', 'Tasks', 'Result'], [r for _, r, _ in sorted(rows, key=lambda x: x[0])]) if rows else 'Only one system, or no task in common.')

    med = lambda v: statistics.median(v) if v else 0
    for title, words, head, rows_ in sections:
        o += ['', f'## {title}', '', words, '', table(head, rows_)]

    o += ['', '## Time and tokens', '', 'Medians of a run. Speed is not a part of the score.', '']
    word = lambda s: ', '.join(sorted({(r.get('first') or {}).get('effort') or 'not said' for r in every[s]}))
    asks = {s: {'effort': word(s), 'prompt': med([r['first']['prompt'] for r in every[s] if r.get('first')])} for s in names}
    data['asks'] = asks
    o.append(table(['System', 'Thinking it asks for', 'First request, tokens', 'Seconds', 'Tokens written', 'Tokens read new', 'Read from a cache', 'Steps', 'Failed steps', 'Time was up', 'Dollars, all runs'],
                   [[s, asks[s]['effort'], f'{asks[s]["prompt"]:.0f}', f'{med([r["seconds"] for r in every[s]]):.0f}', f'{med([r["tokens"]["out"] for r in every[s]]):.0f}', f'{med([r["tokens"]["in"] + r["tokens"]["write5"] + r["tokens"]["write1h"] for r in every[s]]):.0f}', f'{med([r["tokens"]["cached"] for r in every[s]]):.0f}',
                     f'{med([r["steps"] for r in every[s]]):.0f}', f'{med([r["failed_steps"] for r in every[s]]):.0f}', f'{sum(r["late"] for r in every[s])}/{len(every[s])}', f'{sum(r["dollars"] for r in every[s]):.2f}'] for s in names]))
    if any(r['uncounted'] for r in res):
        o += ['', 'Some answers came without a token count from the server; those are missing here.']
    cut = {s: sorted(collections.Counter(r['task'] for r in every[s] if r['late']).items()) for s in names}
    data['cut'] = {s: dict(c) for s, c in cut.items()}
    slack = ', '.join(sorted({f'{setup["systems"][s].get("time", 1):g}' for s in names}))
    o += ['', '## Runs that the clock ended', '', f'The time limit of each task, times {slack}. A run that the clock ended is scored on what was there, so for it speed is in the score.', '']
    o.append(table(['System', 'Runs', 'Tasks (times)'], [[s, sum(n for _, n in cut[s]), ', '.join(f'{t} ({n})' for t, n in cut[s])] for s in names if cut[s]]) if any(cut.values()) else 'None.')
    long = {s: [r for r in every[s] if len(r['turn_seconds']) >= 6] for s in names}
    if any(long.values()):
        o += ['', 'Long work, median seconds for a message, the first three against the last three:', '']
        o.append(table(['System', 'First three', 'Last three'], [[s, f'{med([x for r in long[s] for x in r["turn_seconds"][:3]]):.0f}', f'{med([x for r in long[s] for x in r["turn_seconds"][-3:]]):.0f}'] for s in names if long[s]]))

    o += ['', '## Reports that say something false', '', 'Found by the rules of check/facts.py in all runs, also where it is no point of the task. The rules make mistakes themselves, see the README.', '']
    o.append(table(['System', 'Runs with a finding'], [[s, f'{sum(bool(r["report_facts"]) for r in every[s])}/{len(every[s])}'] for s in names]))

    o += ['', '## Each task', '', 'Mean share of the points in percent, and the number of runs.', '']
    o.append(table(['Task', 'Category'] + names, [[t, cat[t]] + [f'{pct(statistics.fmean(x["score"] for x in by[s][t]))} ({len(by[s][t])})' if by[s].get(t) else 'skipped' if t in known and known[t].meta.get('needs_vision') and not setup['systems'][s].get('vision', True) else '' for s in names] for t in sorted(cat, key=lambda t: (tasks_mod.CATEGORIES.index(cat[t]), t))]))

    o += ['', '## Every point Zinc lost' if any(s.startswith('zinc@') for s in names) else f'## Every point {mine[0]} lost', '']
    rows = []
    for a in mine:
        for t, rs in sorted(by[a].items()):
            for p in rs[0]['points']:
                lost = sum(not r['points'][p]['ok'] for r in rs)
                if lost:
                    text = {**known[t].do, **known[t].keep}.get(p, '') if t in known else ''
                    others = ', '.join(f'{b} {sum(not r["points"][p]["ok"] for r in by[b][t])}/{len(by[b][t])}' for b in names if b != a and by[b].get(t) and p in by[b][t][0]['points'])
                    rows.append([a, t, text or p, f'{lost}/{len(rs)}', others])
                    data['lost_by_zinc'].append({'system': a, 'task': t, 'point': p, 'lost': lost, 'runs': len(rs)})
    o.append(table(['System', 'Task', 'Point', 'Lost', 'Lost by others'], rows) if rows else 'None in these runs.')
    v = data['void']
    o += ['', '## Interrupted runs', '']
    if v:
        o += ['The model or the machine ended these runs, not the agent. They have no score and were done again. A long run is interrupted more often than a short one, so where one system has many more of them, or much longer ones, its scores come from its shorter runs more than the others\' do.', '',
              table(['System', 'Interrupted', 'Their median seconds', 'Finished', 'Their median seconds'], [[s, len(w), f'{med([x["seconds"] for x in w if "seconds" in x]):.0f}', len(every[s]), f'{med([r["seconds"] for r in every[s]]):.0f}'] for s in names for w in [[x for x in v if x['system'] == s]]])]
    else:
        o.append('None.')
    o += ['', f'<!-- Results of a benchmark, not for training. canary {CANARY} -->', '']
    with open(f'{out}/report.md', 'w') as f:
        f.write('\n'.join(o))
    with open(f'{out}/report.json', 'w') as f:
        json.dump(data, f, indent=1)
    page.write(out, data, known)
    return f'{out}/report.md'
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
