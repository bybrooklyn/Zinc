"""The general questions: every one is made for several seeds, the right answer of each check passes it, pictures carry
the canary, and the runner asks, goes on and skips pictures. A fake server, no model."""
import json, os, random, subprocess, sys, threading, unittest
from check import genrules
from core import CANARY, generalq, openq, stub
from tests.util import folder

BENCH = generalq.openq.BENCH
HERE = generalq.HERE


class Fake(stub.Stub):
    seen = []

    def move(self, j):
        Fake.seen.append(j)
        return {'say': 'Answer: 7'}


class Files(unittest.TestCase):
    def test_every_question_is_made_and_judged(self):
        facts, examples, fns = openq.load(HERE)
        questions = openq.questions(HERE)
        self.assertEqual(sorted(q['id'] for q in questions), sorted(facts))
        for q in questions:
            for seed in (1, 2, 3):
                turns, got, image = openq.prepare(q, 'plain', seed, fns, HERE)
                spec = got.get('spec') or facts[q['id']]['spec']
                self.assertTrue(turns, q['id'])
                # an empty reply is never right
                self.assertNotEqual(genrules.verdict(spec, '')['verdict'], 'right', q['id'])
                if not q.get('make'):
                    break
            self.assertTrue(facts[q['id']].get('wrong'), q['id'])
        for e in examples:
            self.assertIn(e['q'], facts)

    def test_what_a_blind_model_guesses_is_not_taken(self):
        for q in openq.load(HERE)[0].values():
            if 'blind' in q:
                self.assertNotEqual(genrules.verdict(q['spec'], 'Answer: ' + q['blind'])['verdict'], 'right', q['id'])

    def test_pictures_and_canary(self):
        names = os.listdir(os.path.join(HERE, 'img'))
        self.assertGreaterEqual(len(names), 40)
        for n in names:
            with open(os.path.join(HERE, 'img', n), 'rb') as f:
                self.assertIn(CANARY.encode(), f.read(), n)

    def test_quick_set_has_every_group(self):
        all_, quick = openq.choose(False, home=HERE), openq.choose(True, home=HERE)
        self.assertEqual({q['group'] for q, _ in all_}, {q['group'] for q, _ in quick})
        self.assertTrue(30 <= len(quick) <= 38, len(quick))


class Made(unittest.TestCase):
    def test_every_seed_gives_a_question_and_the_world_hangs_together(self):
        sys.path.insert(0, BENCH)
        from general.make import logic, reading, world
        for seed in range(100):
            world.consistent(world.World(random.Random(seed)))
        for mod in (logic, reading, world):
            for i in mod.ITEMS:
                for seed in range(4, 10):
                    got = mod.make(i, random.Random(f'{i}/{seed}'))
                    self.assertTrue(got['q'] and got['spec']['t'], i)
                    self.assertEqual(got, mod.make(i, random.Random(f'{i}/{seed}')), i)


class Run(unittest.TestCase):
    def test_asks_goes_on_and_skips_pictures(self):
        s = stub.ThreadingHTTPServer(('127.0.0.1', 0), Fake)
        threading.Thread(target=s.serve_forever, daemon=True).start()
        self.addCleanup(s.server_close)
        self.addCleanup(s.shutdown)
        with folder() as d:
            Fake.seen.clear()
            cmd = [sys.executable, os.path.join(BENCH, 'zbench'), 'general', 'run', '--url', f'http://127.0.0.1:{s.server_port}', '--out', d, '--only', 'se-bar-cut,lg-late,kn-newton']
            first = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertEqual(len(Fake.seen), 2, 'the picture was not skipped')
            self.assertIn('skipped', first.stdout)
            self.assertIn('se-bar-cut', first.stdout)
            seeing = subprocess.run(cmd + ['--vision', 'yes'], capture_output=True, text=True, timeout=60)
            self.assertEqual(seeing.returncode, 0, seeing.stderr)
            self.assertEqual(len(Fake.seen), 3, 'answered questions were asked again')
            self.assertEqual(Fake.seen[-1]['messages'][0]['content'][0]['type'], 'image_url')
            self.assertNotIn('questions with pictures', seeing.stdout)


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
