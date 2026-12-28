"""count.py: the numbers in README.md, counted, not typed. `./zbench count` writes them, tests/test_tasks.py holds the
README to them."""
import math, os, re
from . import sets, tasks

README = os.path.join(os.path.dirname(tasks.ROOT), 'README.md')
NAMES = {'coding': 'Coding', 'apps': 'Apps', 'data': 'Data', 'ops': 'Ops', 'office': 'Office', 'media': 'Media', 'reverse': 'Reverse', 'teach': 'Teaching', 'care': 'Care', 'long': 'Long', 'knowledge': 'Knowledge', 'everyday': 'Everyday', 'research': 'Research'}
APART, SCATTER = 0.12, 0.2  # assumed: how two programs differ from task to task, and how one run scatters (of 0 to 1)


def sees(n, repeats):
    """The difference, in points, that n tasks would show in four races of five. Computed, not measured."""
    return 280 * math.sqrt((APART ** 2 + 2 * SCATTER ** 2 / repeats) / n)


def numbers(text):
    """README's text with every counted number as it is now."""
    every = tasks.load()
    for c, name in NAMES.items():
        text = re.sub(rf'(?m)^(\| {name} \| )\d+( \|)', rf'\g<1>{sum(t.category == c for t in every)}\2', text)
    for s, repeats in (('quick', 1), ('standard', 1), ('all', 3)):
        n = len(tasks.load([s]))
        text = re.sub(rf'(?m)^(\| `{s}` \|.*\| about )\d+( points \|)$', rf'\g<1>{sees(n, repeats):.0f}\2', text)
        text = re.sub(rf'(?m)^(\| `{s}` \| )\d+( tasks)', rf'\g<1>{n}\2', text)
    points = [len(t.do) + len(t.keep) for t in every if t.category != 'knowledge']
    text = re.sub(r'Most tasks have \d+ to \d+ points', f'Most tasks have {min(points)} to {max(points)} points', text)
    return re.sub(r'(tasks in all: )\d+', rf'\g<1>{len(every)}', text)


def write():
    with open(README, encoding='utf-8') as f:
        text = f.read()
    with open(README, 'w', encoding='utf-8') as f:
        f.write(numbers(text))
    return README
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
