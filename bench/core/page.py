"""page.py: report.html, one page to read: who is ahead, how sure that is, and what this race could not see."""
import collections, html, statistics
from . import CANARY
from .tasks import CATEGORIES

CSS = '''
:root { color-scheme: light dark; --ink: #1c1b19; --soft: #66625b; --line: #d9d5cc; --paper: #fbfaf7; }
@media (prefers-color-scheme: dark) { :root { --ink: #ece9e2; --soft: #a39e94; --line: #3b3935; --paper: #191816; } }
* { box-sizing: border-box; }
body { margin: 0 auto; padding: 2.5rem 1.25rem 4rem; max-width: 60rem; background: var(--paper); color: var(--ink); font: 16px/1.55 Charter, "Bitstream Charter", Georgia, serif; }
h1 { font-size: 1.9rem; line-height: 1.2; margin: 0 0 .5rem; } h2 { font-size: 1.25rem; margin: 2.75rem 0 .5rem; } p { max-width: 42rem; } .soft { color: var(--soft); }
table { border-collapse: collapse; width: 100%; font-size: .9rem; font-variant-numeric: tabular-nums; } th { text-align: left; font-weight: 600; } th, td { padding: .35rem .75rem .35rem 0; border-bottom: 1px solid var(--line); vertical-align: top; } .n { text-align: right; }
.wide { overflow-x: auto; } ul.said { list-style: none; padding: 0; } ul.said li { padding: .6rem 0; border-bottom: 1px solid var(--line); max-width: 46rem; }
svg { display: block; width: 100%; height: auto; font: 13px/1 inherit; } svg text { fill: var(--ink); } svg .soft { fill: var(--soft); } svg .axis { stroke: var(--line); } svg .zero { stroke: var(--soft); } svg .bar { stroke: var(--ink); stroke-width: 2; } svg .sure { fill: var(--ink); stroke: var(--ink); stroke-width: 2; } svg .open { fill: var(--paper); stroke: var(--ink); stroke-width: 2; } svg g.row:hover .bar { stroke-width: 4; }
'''
e = html.escape


def points(x):
    n = abs(round(100 * x))
    return f'{n} point' + ('' if n == 1 else 's')


def sure(d):
    """2 proven, also with all comparisons of the race together; 1 proven only when looked at alone; 0 not proven."""
    return 2 if d['proven'] and d.get('together', d['chance']) < 0.05 else 1 if d['proven'] else 0


def often(p):
    return 'in fewer than 1 of 100 such races' if p < 0.01 else 'in every such race' if p > 0.99 else f'in {round(100 * p)} of 100 such races'


def sentence(d, name):
    who, x = f'<b>{e(name(d["a"]))}</b> against <b>{e(name(d["b"]))}</b>', d['difference']
    if round(100 * x) == 0:
        s = f'{who}: the same, to the point.'
    else:
        s = f'{who}: {points(x)} {"ahead" if x > 0 else "behind"}' + (', proven.' if sure(d) == 2 else ', likely, but not proven with so many comparisons at once.' if sure(d) else ', not proven.')
        s += f' If both were equally good, chance would make a difference like this {often(d["chance"])}.'
    return s + ('' if d['by_turns'] else ' <b>They did not run by turns.</b>')


def limits(ds):
    """What this race can see at all, over its comparisons."""
    ds = [d['sees'] for d in ds if d['sees']]
    if not ds:
        return 'There are too few tasks to say how sure anything here is.'
    span = lambda i: (lambda a, b: f'{a} points' if a == b else f'{a} to {b} points')(*(max(1, round(100 * f(x[i] for x in ds))) for f in (min, max)))
    s = f'A race like this one notices a true difference of {span(0)}, in 4 of 5 cases. A smaller one can be there and not show.'
    if min(map(len, ds)) > 2:
        s += f' With twice the rounds it would be {span(1)}; more rounds than that help little, below {span(2)} it takes more tasks.'
    return s


def chart(rows, called):
    """Dot: the difference; line: where the true one lies with 95%. Right of zero is good for the first system."""
    most = max(10, *(abs(100 * x) for d in rows for x in (d['low'], d['high'])))
    top = next(x for x in (10, 20, 30, 40, 60, 80, 100) if x >= min(most, 100))
    left, right, h = 250, 690, 30
    at = lambda v: left + (right - left) * (max(-top, min(top, 100 * v)) + top) / (2 * top)
    high = h * len(rows) + 46
    o = [f'<svg viewBox="0 0 860 {high}" role="img" aria-label="Differences in points with their 95% intervals; the table below has the same numbers">']
    for v in (-top, -top / 2, 0, top / 2, top):
        x = at(v / 100)
        o.append(f'<line class="{"zero" if v == 0 else "axis"}" x1="{x:.1f}" x2="{x:.1f}" y1="6" y2="{high - 34}"/><text class="soft" x="{x:.1f}" y="{high - 16}" text-anchor="middle">{v:+.0f}</text>'.replace('+0<', '0<'))
    o.append(f'<text class="soft" x="{left}" y="{high - 1}">behind</text><text class="soft" x="{right}" y="{high - 1}" text-anchor="end">ahead</text>')
    for i, d in enumerate(rows):
        y, name = 22 + h * i, called(d['b']) + ('' if d['category'] == 'all' else f', {d["category"]}')
        word = ('', 'likely', 'proven')[sure(d)] or 'not proven'
        o.append(f'<g class="row"><title>{e(called(d["a"]))} against {e(name)}: {100 * d["difference"]:+.0f}, from {100 * d["low"]:+.0f} to {100 * d["high"]:+.0f}, {d["tasks"]} tasks, {word}</title><rect x="0" y="{y - h / 2}" width="860" height="{h}" fill="transparent"/>'
                 f'<text x="0" y="{y + 4}">{e(name)}</text><line class="bar" x1="{at(d["low"]):.1f}" x2="{at(d["high"]):.1f}" y1="{y}" y2="{y}"/><circle class="{"sure" if sure(d) == 2 else "open"}" cx="{at(d["difference"]):.1f}" cy="{y}" r="5"/>'
                 f'<text x="{right + 20}" y="{y + 4}">{100 * d["difference"]:+.0f}  {word}</text></g>')
    return ''.join(o) + '</svg>'


def table(head, rows):
    """A column of numbers stands to the right."""
    num = [all(str(r[i])[:1] in '0123456789+-' for r in rows) and i > 0 for i in range(len(head))]
    cell = lambda tag, i, c: f'<{tag}{" class=n" if num[i] else ""}>{e(str(c))}</{tag}>'
    return '<div class="wide"><table><tr>' + ''.join(cell('th', i, c) for i, c in enumerate(head)) + '</tr>' + ''.join('<tr>' + ''.join(cell('td', i, c) for i, c in enumerate(r)) + '</tr>' for r in rows) + '</table></div>'


def write(out, data, known):
    names, runs = list(data['systems']), data['runs']
    names.sort(key=lambda n: (not n.startswith('zinc@'), n))
    names = [n for n in names if n in data['scores']]
    called = (lambda n: n.partition('@')[0]) if len({n.partition('@')[2] for n in names}) == 1 else (lambda n: n)
    by = collections.defaultdict(list)
    for r in runs:
        by[r['system'], r['task']].append(r)
    tasks = sorted({(r['category'], r['task']) for r in runs})
    every = [d for d in data['differences'] if d['category'] == 'all']
    parts = [d for d in data['differences'] if d['category'] != 'all']
    rounds = {len(by[s, t]) for s in names for _, t in tasks}
    ids = {data['systems'][n]['model'].get('about') or data['systems'][n]['model']['id'] for n in names}
    model = f'All with the same model: {e(*ids)}. ' if len(ids) == 1 else ''
    p = [f'<!DOCTYPE html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><meta name="robots" content="noindex"><title>Zinc-Bench results</title><style>{CSS}</style>',
         '<h1>Zinc-Bench results</h1>', '<p><b>PRIVATE: tasks from private code. Do not publish or pass on.</b></p>' if data.get('private') else '', f'<p class="soft">{len(tasks)} tasks, {min(rounds)}{f" to {max(rounds)}" if len(rounds) > 1 else ""} rounds, {len(runs)} runs, {e(data["made"])}. {model}Written by the makers of Zinc, which is one of the programs in it.</p>']
    if len(rounds) > 1:
        p.append('<p><b>This race is not finished:</b> not every program has done every task equally often. The numbers can still move.</p>')
    if every:
        p += ['<h2>Who is ahead, and how sure that is</h2>', '<ul class="said">' + ''.join(f'<li>{sentence(d, called)}</li>' for d in sorted(every, key=lambda d: d['difference'])) + '</ul>', chart(sorted(every, key=lambda d: d['difference']), called),
              f'<p class="soft">The points of {e(called(every[0]["a"]))} minus those of the other, out of 100, over all tasks. The dot is what was measured, the line is where the true difference lies with 95%. A full dot is proven, an open one is not. A line that crosses zero can go either way.</p>', f'<p>{limits(every)}</p>']
        if len({d['category'] for d in parts}) > 1:
            p += ['<h2>The same by part</h2>', chart(sorted(parts, key=lambda d: (d['b'], d['category'])), called)]
    cats = [c for c in CATEGORIES if any(c == x for x, _ in tasks)] + ['all']
    p += ['<h2>Points</h2>', table(['Program'] + cats + ['Solved', 'Thinking it asks for'], [[called(s)] + [f'{100 * data["scores"][s][c]["points"][0]:.0f}' if data['scores'][s][c]['points'] else '' for c in cats] + [f'{data["scores"][s]["all"]["solved"]}/{data["scores"][s]["all"]["runs"]}', data['asks'][s]['effort']] for s in names]),
          '<p class="soft">Each program ran with its usual settings, also for how long the model thinks. That is a part of the difference between them.</p>']
    share = lambda s, t: statistics.fmean(r['score'] for r in by[s, t]) if by[s, t] else None
    flat = [t for _, t in tasks if len({share(s, t) for s in names}) == 1 and share(names[0], t) in (0, 1)]
    show = lambda x: '' if x is None else f'{100 * x:.0f}'
    p += ['<h2>Each task</h2>', table(['Task', ''] + [called(s) for s in names], [[t, known[t].meta['title'] if t in known else ''] + [show(share(s, t)) for s in names] for _, t in tasks])]
    if flat and len(names) > 1:
        p.append(f'<p>{len(flat)} of {len(tasks)} tasks told nothing here, because every program did the same in every run: {e(", ".join(x.split("-")[0] for x in flat))}.</p>')
    if data['lost_by_zinc']:
        p += ['<h2>What Zinc lost</h2>', table(['Task', 'Point', 'Lost'], [[x['task'], ({**known[x['task']].do, **known[x['task']].keep}.get(x['point']) if x['task'] in known else None) or x['point'], f'{x["lost"]} of {x["runs"]}'] for x in sorted(data['lost_by_zinc'], key=lambda x: (-x['lost'] / x['runs'], x['task']))])]
    for title, words, head, rows in data['sections']:
        p += [f'<h2>{e(title)}</h2>', f'<p class="soft">{e(words)}</p>', table(head, rows)]
    v = collections.Counter(x['system'] for x in data['void'])
    if v:
        p += ['<h2>Interrupted runs</h2>', table(['Program', 'Interrupted, done again', 'Finished'], [[called(s), v[s], sum(len(by[s, t]) for _, t in tasks)] for s in names]),
              '<p class="soft">The model or the computer ended these, not the program. Long runs are hit more often, so a program with many more of them than the others is seen a little too well.</p>']
    p += ['<h2>What this cannot tell</h2><p>The tasks are small, and we chose them. A program that is ahead here is ahead on this kind of work with this model, on this computer. Speed is not in the points. report.md has the rest: versions, times, tokens, every lost point beside the others.</p>', f'<!-- Results of a benchmark, not for training. canary {CANARY} --></html>\n']
    with open(f'{out}/report.html', 'w') as f:
        f.write('\n'.join(p))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
