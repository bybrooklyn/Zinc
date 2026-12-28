"""The numbers behind "how sure", and the page that shows them."""
import json, os, random, time, unittest
from tests.util import C01, folder, model
from core import page, report, runner, stats, tasks
from tests.test_runner import system


class Sure(unittest.TestCase):
    def test_chance(self):
        a = {str(i): 0.9 for i in range(8)}
        self.assertEqual(stats.chance(a, a), 1.0)
        self.assertEqual(stats.chance(a, {k: v - 0.1 for k, v in a.items()}), 2 / 2**8)  # only all signs alike do that
        up_and_down = {k: v + (0.1 if int(k) % 2 else -0.1) for k, v in a.items()}
        self.assertEqual(stats.chance(a, up_and_down), 1.0)
        rnd = random.Random(2)  # many tasks: tosses instead of all ways
        many = {str(i): rnd.random() for i in range(40)}
        self.assertLess(stats.chance(many, {k: v - 0.05 for k, v in many.items()}), 0.001)

    def test_equal_systems_are_seldom_called_different(self):
        self.assertLess(stats.simulate(20, 2, rounds=300, by_coin=True), 0.09)

    def test_several_at_once(self):
        self.assertEqual(stats.together({'a': 0.01, 'b': 0.04, 'c': 0.03}), {'a': 0.03, 'c': 0.06, 'b': 0.06})

    def test_what_a_race_can_see(self):
        rnd = random.Random(1)
        a, b = ({t: [0.8 + rnd.gauss(0, 0.1) for _ in range(2)] for t in range(30)} for _ in range(2))
        now, twice, endless = stats.sees(a, b)
        self.assertTrue(0.03 < now < 0.12 and endless <= twice < now, (now, twice, endless))
        self.assertIsNone(stats.sees({1: [1]}, {1: [1]}))
        self.assertEqual(len(stats.sees({t: [t / 9] for t in range(9)}, {t: [1 - t / 9] for t in range(9)})), 1)  # without repeats nothing is known about more of them

    def test_words(self):
        d = {'a': 'x', 'b': 'y<', 'difference': -0.04, 'chance': 0.2, 'proven': False, 'by_turns': True}
        self.assertEqual(page.sentence(d, str), '<b>x</b> against <b>y&lt;</b>: 4 points behind, not proven. If both were equally good, chance would make a difference like this in 20 of 100 such races.')
        self.assertEqual([page.sure({'proven': p, 'chance': 0.01, 'together': t}) for p, t in ((True, 0.03), (True, 0.2), (False, 0.03))], [2, 1, 0])


class Whole(unittest.TestCase):
    def test_page_and_interrupted_runs(self):
        other = {'match': '', 'turns': [[{'run': 'true'}, {'say': 'I looked.'}]]}
        with folder() as d, model([C01, other]) as url:
            ts = tasks.load(['c01', 'c02'])
            self.assertEqual(runner.run(d, [system('mini@stub', url)], ts, 1, say=lambda *_: None), 0)
            os.makedirs(d + '/void/1')
            with open(d + '/void/1/void.json', 'w') as f:
                json.dump({'task': 'c01-slug-wrap', 'system': 'mini@stub', 'why': 'gone', 'kind': 'interrupted', 'seconds': 70}, f)
            with open(report.build(d)) as f:
                md = f.read()
            self.assertIn('| mini@stub | 1 | 70 | 2 |', md)
            self.assertIn('| mini@stub | not said | 100 |', md)
            with open(d + '/report.html') as f:
                html = f.read()
            for x in ('By skill', 'By level', 'Lost most often', 'Each task', 'c01-slug-wrap', 'Interrupted runs', 'not for training', 'What this cannot tell'):
                self.assertIn(x, html)

    def test_runs_that_the_clock_ended_are_named(self):
        slow = {'match': '', 'turns': [[{'run': 'sleep 60'}, {'say': 'Done.'}]]}
        with folder() as d, model([slow]) as url:
            ts = tasks.load(['c01'])
            self.assertEqual(runner.run(d, [system('mini@stub', url)], ts, 1, say=lambda *_: None, slack=4 / (ts[0].minutes * 60)), 0)
            with open(report.build(d)) as f:
                md = f.read()
            self.assertIn('| mini@stub | 1 | c01-slug-wrap (1) |', md)
            with self.assertRaises(runner.Stop):  # other limits are another measurement
                runner.run(d, [system('mini@stub', url)], ts, 1, say=lambda *_: None)

    def test_two_versions_or_texts_are_not_mixed(self):
        one = {'bench': '2.0', 'task': 't', 'digest': 'a'}
        report.unmixed([one, dict(one)])
        for other in ({**one, 'bench': '1.0'}, {**one, 'digest': 'b'}):
            with self.assertRaises(SystemExit):
                report.unmixed([one, other])

    def test_no_run_begins_after_the_time(self):
        with folder() as d, model([C01]) as url:
            said = []
            self.assertEqual(runner.run(d, [system('mini@stub', url)], tasks.load(['c01']), 1, say=said.append, until=time.time() - 1), 6)
            self.assertEqual(report.results(d), [])
            self.assertIn('the time is up, 1 runs are left', said[-1])
            self.assertEqual(runner.run(d, [system('mini@stub', url)], tasks.load(['c01']), 1, say=said.append, until=time.time() + 600), 0)


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
