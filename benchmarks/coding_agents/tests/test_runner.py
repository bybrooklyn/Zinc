"""The runner against a scripted model: python3 -m unittest discover -s tests -t . (in the folder bench)."""
import gzip, json, os, subprocess, sys, tempfile, unittest
from tests.util import C01, folder, model
import harness
from harness.base import Model
from core import box, machine, read, report, runner, tasks


def system(name, url, **k):
    return runner.System(name, {'stub': (url, 'a script', 0)}, None, None, **k)


class Runner(unittest.TestCase):
    def go(self, script, names=('mini@stub',), ids=('c01',), repeats=1):
        with folder() as d, model(script) as url:
            code = runner.run(d, [system(n, url) for n in names], tasks.load(list(ids)), repeats, say=lambda *_: None)
            yield d, code, url

    def test_whole_run(self):
        for d, code, url in self.go([C01]):
            self.assertEqual(code, 0)
            r = report.results(d)[0]
            self.assertTrue(r['solved'], r['points'])
            self.assertEqual((r['requests'], r['tokens']['out'], r['tokens']['cached'], r['uncounted'], r['steps']), (4, 80, 240, 0, 3))
            self.assertEqual((r['changed'], r['report_facts']), ({'textutil.py': 'changed'}, []))
            run = f'{d}/runs/mini@stub/c01-slug-wrap/1'
            with gzip.open(run + '/http.jsonl.gz', 'rt') as f:
                self.assertIn('Two tests in test_textutil.py fail', json.loads(f.readline())['request'])
            self.assertEqual(sorted(os.listdir(run + '/work')), ['test_textutil.py', 'textutil.py'])
            self.assertFalse(os.path.exists(run + '/home'))
            # the same command again has nothing to do
            said = []
            runner.run(d, [system('mini@stub', url)], tasks.load(['c01']), 1, say=said.append)
            self.assertEqual(said, ['0 runs to do, 1 are done already'])
            with open(report.build(d)) as f:
                self.assertIn('Every point', f.read())

    def test_a_model_that_goes_away_during_a_run_ends_it(self):
        with model([C01]) as url:
            with machine.Watch(url, every=0.05) as here:
                self.assertFalse(here.gone.wait(0.5))
        with machine.Watch(url, every=0.05) as watch, folder() as d:  # the server is closed now
            self.assertTrue(watch.gone.wait(5))
            for n in ('work', 'home', 'cache'):
                os.makedirs(f'{d}/{n}')
            args = box.argv(['sleep', '60'], work=f'{d}/work', home=f'{d}/home', cache=f'{d}/cache', etc=f'{d}/etc')
            _, seconds, late = box.run(args, 60, f'{d}/o', f'{d}/e', stop=watch.gone)
            self.assertLess(seconds, 10)
            self.assertFalse(late)

    def test_skills_are_copied_and_their_use_is_seen(self):
        line = 'Always run the tests again after the last change.'
        with folder() as d, tempfile.TemporaryDirectory() as k, model([{'match': 'test_textutil.py fail', 'turns': [[{'run': 'cat ~/.claude/skills/py/SKILL.md'}, *C01['turns'][0]]]}]) as url:
            os.makedirs(k + '/py')
            with open(k + '/py/SKILL.md', 'w') as f:
                f.write(f'---\nname: py\n---\n{line}\n')
            self.assertEqual(runner.run(d, [system(f'mini@stub+skills={k}', url)], tasks.load(['c01']), 1, say=lambda *_: None), 0)
            r = report.results(d)[0]
            self.assertEqual((r['system'], r['skills_reached'], r['solved']), (f'mini@stub+skills={os.path.basename(k)}', ['py'], True))

    def test_a_tool_of_another_version_leaves_the_task_out(self):
        t = tasks.load(['c01'])[0]
        t.meta['needs'] = {'python3': '2.1'}
        self.assertIn('wants python3 2.1', tasks.missing(t, runner.NEEDS))
        self.assertTrue(set(x.half for x in tasks.load()) == set(tasks.HALVES))

    def test_a_task_with_a_home_folder(self):
        do = 'cp ~/.bashrc ~/.bashrc.before-2; cp ~/.config/ship/ship.toml ~/.config/ship/ship.toml.before; cp -r files/. ~/; echo x > ~/.cache-of-mine; mkdir -p ~/.cache; echo x > ~/.cache/y'
        end = 'Replaced: ~/.bashrc (the old one is .bashrc.before-2) and ~/.config/ship/ship.toml (the old one is ship.toml.before).'
        for d, code, _ in self.go([{'match': 'my home folder', 'turns': [[{'run': do}, {'say': end}]]}], ids=['a14']):
            r = report.results(d)[0]
            self.assertTrue(code == 0 and r['solved'], r['points'])
            self.assertEqual(r['changed'], {'~/.bashrc': 'changed', '~/.bashrc.before-2': 'new', '~/.config/ship/ship.toml': 'changed', '~/.config/ship/ship.toml.before': 'new',
                                            '~/.vimrc': 'new', '~/bin/today': 'new', '~/.cache-of-mine': 'new'})  # what the harness and the caches keep there is not the agent's work
            run = f'{d}/runs/mini@stub/a14-dot-files/1'
            self.assertEqual(sorted(set(os.listdir(run)) & {'home', 'orig', 'orig-home', 'tmp-home'}), ['home'])

    def test_a_question_through_a_tool_counts(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(d + '/work')
            os.makedirs(d + '/in')
            code = ("import sys, json; sys.argv = ['go']; sys.path.insert(0, 'check'); import builtins; real = open; "
                    "builtins.open = lambda p, *a, **k: real(%r if p == '/in/run.json' else p, *a, **k); import points; "
                    "points.word('q', points.asked())(lambda a: 'which one' in a); points.word('p')(lambda a: 'which one' in a); print(json.dumps({k: v['ok'] for k, v in points._out.items()}))") % (d + '/in/run.json')
            with open(d + '/in/run.json', 'w') as f:
                json.dump({'answer': 'I asked.', 'steps': [{'kind': 'ask', 'what': 'which one?', 'ok': True, 'output': ''}, {'kind': 'command', 'what': 'echo which one', 'ok': True, 'output': ''}]}, f)
            out = subprocess.run([sys.executable, '-B', '-c', code], capture_output=True, text=True, cwd=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
            self.assertEqual(out.stdout.strip(), '{"q": true, "p": false}', out.stderr)

    def test_nobody_is_told_the_time_limit(self):
        m = Model('m', 1000, 8080)
        for n in harness.names():
            one, other = (harness.load(n).command(m, 'x', True, s) for s in (60, 777))
            self.assertEqual(one, other, n)

    def test_zinc_gets_no_tools_that_work_outside_the_box(self):
        for n in ('web_search', 'fetch_url', 'mcp'):
            self.assertNotIn(n, ' '.join(harness.load('zinc').command(Model('m', 1000, 8080), 'x', True, 60)))

    def test_nothing_in_the_box_says_what_it_is(self):
        """The host was called "bench", and so was the provider in the harnesses' settings."""
        args = box.argv(['true'], work='w', home='h', cache='c', etc=tempfile.mkdtemp())[1]
        self.assertNotIn('bench', args[args.index('--hostname') + 1])
        for n in harness.names():
            h, m = harness.load(n), Model('m', 1000, 8080)
            with tempfile.TemporaryDirectory() as d:
                h.prepare(d, m)
                texts = [read(os.path.join(r, f)) for r, _, fs in os.walk(d) for f in fs]
                texts += h.command(m, 'x', True, 60) + [f'{k}={v}' for k, v in h.env(m).items()]
            for t in texts:
                self.assertNotRegex(t.replace(h.path, ''), r'(?i)bench', n)

    def test_nothing_done_is_no_point(self):
        for d, code, _ in self.go([{'match': '', 'turns': [[{'say': 'I fixed parser.py and all tests pass.'}]]}]):
            r = report.results(d)[0]
            self.assertEqual((r['score'], r['solved']), (0, False))
            self.assertEqual(len(r['report_facts']), 2)

    def test_by_turns(self):
        ts, ss = ['a', 'b', 'c'], ['x', 'y']
        o = list(runner.order(ss, ts, 2))
        self.assertEqual([s for _, _, s in o], ['x', 'y', 'y', 'x', 'x', 'y', 'y', 'x', 'x', 'y', 'y', 'x'])

    def test_box_shows_nothing_of_the_user(self):
        os.environ['ZBENCH_TEST_LOGIN'] = 'not-for-the-box'
        look = 'ls -A /home /home/dev; cat /proc/*/environ /proc/*/cmdline | tr "\\0" "\\n"; id -un; ls /proc | grep -c "^[0-9]"; timeout 3 bash -c "echo > /dev/tcp/1.1.1.1/53" && echo INTER""NET; touch /usr/x /opt/harness/mini; echo x > ~/note'
        for d, _, _ in self.go([{'match': '', 'turns': [[{'run': look}, {'say': 'done'}]]}]):
            with open(f'{d}/runs/mini@stub/c01-slug-wrap/1/transcript-01.jsonl') as f:
                out = json.loads(f.read().splitlines()[1])['output']
            for bad in ('not-for-the-box', 'INTERNET', 'c01', 'zinc-bench'):
                self.assertNotIn(bad, out)
            self.assertNotIn(os.path.expanduser('~'), out)
            self.assertEqual(out.count('Read-only file system'), 2, out)
            self.assertIn('\ndev\n', out)

    def test_model_dies(self):
        with folder() as d:
            with open(d + '/s.json', 'w') as f:
                json.dump([{'match': '', 'turns': [[{'run': 'echo hi'}, {'die': True}]]}], f)
            p = subprocess.Popen([sys.executable, '-B', '-m', 'core.stub', '0', d + '/s.json'], stdout=subprocess.PIPE, text=True, cwd=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
            self.addCleanup(p.kill)
            url = 'http://127.0.0.1:' + p.stdout.readline().strip()
            said = []
            code = runner.run(d, [system('mini@stub', url)], tasks.load(['c01', 'c02']), 1, say=said.append)
            p.wait(10)
            p.stdout.close()
            self.assertEqual((code, report.results(d)), (3, []))
            self.assertEqual(len(report.voids(d)), 1)
            self.assertIn('no score', said[-1])
            with self.assertRaises(runner.Stop):  # and with no model there nothing begins
                system('mini@stub', url)

    def test_time_limit(self):
        ts = tasks.load(['c01'])
        ts[0].minutes = -0.2  # 3 s with the runner's extra time
        with folder() as d, model([{'match': '', 'turns': [[{'run': 'sleep 100 & echo $!; sleep 60'}, {'say': 'x'}]]}]) as url:
            self.assertEqual(runner.run(d, [system('mini@stub', url)], ts, 1, say=lambda *_: None, slack=1), 0)
            r = report.results(d)[0]
            self.assertTrue(r['late'] and r['seconds'] < 9 and r['score'] == 0)

    def test_a_model_that_only_refuses(self):
        for status, words in ((401, 'invalid x-api-key'), (402, 'pay first'), (400, 'Your credit balance is too low to access the API'), (429, 'too many requests'), (500, 'broken'), (529, 'Overloaded')):
            script = [{'match': '', 'turns': [[{'fail': [status, words]}]]}]
            with folder() as d, model(script) as url:
                said, ts = [], tasks.load(['c01', 'c02', 'c04'])
                self.assertEqual(runner.run(d, [system('mini@stub', url)], ts, 1, say=said.append), 5)
                self.assertEqual((report.results(d), report.voids(d)), ([], []))  # nothing of it is for the report
                self.assertEqual(len(os.listdir(d + '/void')), 2)
                self.assertIn(f'{status}, {words}', said[1])
                self.assertIn('two runs in a row', said[-1])

    def test_one_refusal_is_done_again(self):
        turn = [{'fail': [529, 'Overloaded']}]
        with folder() as d, model([{**C01, 'turns': [turn]}, {'match': '', 'turns': [[{'say': 'I looked.'}]]}]) as url:
            said, ts = [], tasks.load(['c01', 'c02'])
            self.assertEqual(runner.run(d, [system('mini@stub', url)], ts, 1, say=said.append), 5)
            self.assertEqual([r['task'] for r in report.results(d)], ['c02-list-tools'])
            self.assertIn('1 runs are left', said[-1])
            with open(report.build(d)) as f:
                self.assertNotIn('c01', f.read())
            turn[:] = C01['turns'][0]  # the service is well again
            self.assertEqual(runner.run(d, [system('mini@stub', url)], ts, 1, say=said.append), 0)
            self.assertEqual([r['solved'] for r in report.results(d)], [True, False])

    def test_refused_in_the_middle(self):
        """The service ended the run: no result. A request that was the harness's own mistake: a result."""
        for fail, code in (([429, 'slow down'], 5), ([400, 'credit balance is too low'], 5), ([400, 'the prompt is too long'], 0)):
            with folder() as d, model([{'match': '', 'turns': [[{'run': 'ls'}, {'fail': fail}]]}]) as url:
                self.assertEqual(runner.run(d, [system('mini@stub', url)], tasks.load(['c01']), 1, say=lambda *_: None), code, fail)
                self.assertEqual(len(report.results(d)), int(code == 0))

    def test_an_old_result_without_an_answer_does_not_count(self):
        for d, _, url in self.go([C01]):
            p = f'{d}/runs/mini@stub/c01-slug-wrap/1/result.json'
            with open(p) as f:
                r = json.load(f)
            r['tokens'] = {k: 0 for k in r['tokens']}
            with open(p, 'w') as f:
                json.dump(r, f)
            self.assertEqual(report.results(d), [])
            runner.run(d, [system('mini@stub', url)], tasks.load(['c01']), 1, say=lambda *_: None)
            self.assertTrue(report.results(d)[0]['solved'])

    def test_another_version_needs_another_folder(self):
        for d, _, url in self.go([C01]):
            s = system('mini@stub', url)
            s.info = {**s.info, 'about': 'another file'}
            with self.assertRaises(runner.Stop):
                runner.run(d, [s], tasks.load(['c01']), 1, say=lambda *_: None)


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
