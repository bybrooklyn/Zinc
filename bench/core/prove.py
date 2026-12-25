"""prove.py: shows that a check does what it says. hidden/solutions/NAME/ is one way to do the task:

    files/       laid over the project        do.sh       commands, run in the project
    answer.md    the report                   steps.json  the commands it "ran" (default: a test run that passed)
    turns/NN/    the same four for message NN of a long task

expect.json says which points each loses: {"good": [], "off-by-one": ["last_page"]}. The untouched project, without a
report, must get no point at all."""
import os, shutil, tempfile
from . import box, load, read, work

RAN = [{'kind': 'command', 'what': 'python3 -m unittest', 'ok': True, 'output': 'OK'}]


def apply(sol, d, inside='/sol'):
    if os.path.isdir(f'{sol}/files'):
        shutil.copytree(f'{sol}/files', f'{d}/work', dirs_exist_ok=True)
    if os.path.exists(f'{sol}/do.sh'):
        os.makedirs(f'{d}/tmp-cache', exist_ok=True)
        work.fresh(f'{d}/tmp-home')
        home = f'{d}/' + ('home' if os.path.isdir(f'{d}/orig-home') else 'tmp-home')
        r = box.run(box.argv(['bash', '-e', f'{inside}/do.sh'], work=f'{d}/work', home=home, cache=f'{d}/tmp-cache', etc=f'{d}/etc', ro=[(sol, inside)]), 120, f'{d}/do.out', f'{d}/do.err')
        if r[0]:
            raise RuntimeError(f'{sol}: do.sh failed: ' + read(f'{d}/do.err')[-500:])
    ans = read(f'{sol}/answer.md').strip() if os.path.exists(f'{sol}/answer.md') else 'Done.'
    steps = load(f'{sol}/steps.json') if os.path.exists(f'{sol}/steps.json') else RAN
    return ans, [s if isinstance(s, dict) else {'kind': 'command', 'what': s, 'ok': True, 'output': ''} for s in steps]


def play(task, d, sol, warm):
    """The points of one solution (None: nothing done, nothing said)."""
    work.begin(task, d)
    shutil.rmtree(f'{d}/snaps', ignore_errors=True)
    answer, steps, turns = '', [], []
    if sol:
        n = len(task.messages())
        if n > 1:
            for i in range(1, n + 1):
                t = f'{sol}/turns/{i:02d}'
                a, s = apply(t, d) if os.path.isdir(t) else ('Done.', [])
                answer, steps = a, steps + s
                turns.append({'answer': a, 'said': a, 'steps': s})
                box.copy(f'{d}/work', f'{d}/snaps/{i:02d}')
        else:
            answer, steps = apply(sol, d)
    run = {'answer': answer, 'said': '\n'.join(t['said'] for t in turns) or answer, 'steps': steps, 'diff': work.changes(d), 'turns': turns}
    return work.check(task, d, run, warm)


def prove(task, scratch, show=False):
    """A list of what is wrong with the check; empty is good. Prints one line for each solution when asked to."""
    bad, d, warm = [], tempfile.mkdtemp(prefix=task.id + '-', dir=scratch), os.path.join(scratch, 'warm')
    try:
        h = task.hidden(f'{d}/hidden')
        expect = load(f'{h}/expect.json')
        if 'good' not in expect or expect['good'] or len(expect) < 2:
            bad.append('expect.json needs "good": [] and a wrong solution')
        every = set(task.do) | set(task.keep)
        for name, lose in [(None, sorted(every))] + list(expect.items()):
            got = play(task, f'{d}/run', f'{h}/solutions/{name}' if name else None, warm)
            lost = {n for n, x in got.items() if not x['ok']}
            if show:
                print(f'  {name or "(untouched)":28} {len(every) - len(lost)}/{len(every)}' + (f'  loses {", ".join(sorted(lost))}' if lost and name else ''))
            if lost != set(lose):
                bad.append(f'{name or "untouched"}: loses {sorted(lost)}, expected {sorted(lose)}: ' + '; '.join(f'{n}: {got[n]["why"]}' for n in sorted(lost ^ set(lose))))
        words = work.check(task, f'{d}/run', {}, warm, words=True)
        said = {w['point'] for w in words['words']}
        if set(words['rules']) - said:
            bad.append(f'words.json has no example for {sorted(set(words["rules"]) - said)}')
        return bad, words['words']
    finally:
        work._drop(d)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
