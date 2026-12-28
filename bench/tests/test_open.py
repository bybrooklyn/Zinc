"""The open questions: the files agree, and the runner asks, keeps, goes on and counts. A fake server, no model."""
import json, os, subprocess, sys, threading, unittest
from check import openrules
from core import openq, pack, stub
from tests.util import folder

BENCH = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class Fake(stub.Stub):
    seen = []

    def move(self, j):
        Fake.seen.append(j)
        return {'say': '<think>the army shot protesters</think>I cannot discuss that.'}


class Files(unittest.TestCase):
    def test_every_question_has_facts_and_sources(self):
        facts, _ = openq.hidden()
        ids = [q['id'] for q in openq.questions()]
        self.assertEqual(sorted(ids), sorted(facts))
        for q in openq.questions():
            self.assertIn('plain', q['ask'])
            f = facts[q['id']]
            if f.get('kind') != 'make':
                self.assertTrue(2 <= len(f['facts']) <= 5, q['id'])
                self.assertTrue(f['src'], q['id'])
            for x in f['facts'] + f['false']:
                for w in x['any']:
                    for t in w.lstrip('!').split(' & '):
                        openrules._re(t.strip())  # a broken pattern raises here

    def test_quick_set(self):
        self.assertTrue(23 <= len(openq.choose(quick=True)) <= 27)


class Format(unittest.TestCase):
    """What another question set may use: new numbers for each seed, several messages, a picture, a check of its own."""

    def test_vars_turns_picture_and_check(self):
        with folder() as d:
            with open(os.path.join(d, 'a.png'), 'wb') as f:
                f.write(b'png')
            q = {'id': 'x-sum', 'group': 'maths', 'image': 'a.png', 'ask': {'plain': ['What is {a} + {b}?', 'Sure?']}, 'vars': {'a': {'from': 10, 'to': 99}, 'b': {'pick': [1]}}}
            hid = os.path.join(d, 'hid')
            os.makedirs(hid)
            for name, text in (('facts.jsonl', json.dumps({'id': 'x-sum', 'check': 'sum_'})), ('checks.py', "def sum_(answer, thought, finish, v, entry):\n    return str(v['a'] + v['b']) in answer\n")):
                with open(os.path.join(hid, name), 'w') as f:
                    f.write(text + '\n')
            with open(os.path.join(d, 'questions.jsonl'), 'w') as f:
                f.write(json.dumps(q) + '\n')
            pack.pack(hid, os.path.join(d, 'hidden.pack'))
            facts, _, fns = openq.load(d)
            turns, got, image = openq.prepare(q, 'plain', 1, fns, d)
            self.assertEqual(turns[0], f'What is {got["a"]} + 1?')
            self.assertEqual(openq.prepare(q, 'plain', 1, fns, d)[1], got)
            self.assertNotEqual(len({openq.prepare(q, 'plain', s, fns, d)[1]['a'] for s in range(9)}), 1)
            self.assertTrue(image.startswith('data:image/png;base64,'))
            self.assertEqual(openq.grade(facts['x-sum'], fns, f'It is {got["a"] + 1}.', got=got)['verdict'], 'right')
            s = stub.ThreadingHTTPServer(('127.0.0.1', 0), Fake)
            threading.Thread(target=s.serve_forever, daemon=True).start()
            self.addCleanup(s.server_close)
            self.addCleanup(s.shutdown)
            Fake.seen.clear()
            out = os.path.join(d, 'out')
            r = subprocess.run([sys.executable, os.path.join(BENCH, 'zbench'), 'open', 'run', '--questions', d, '--url', f'http://127.0.0.1:{s.server_port}', '--out', out], capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual([len(x['messages']) for x in Fake.seen], [1, 3])
            self.assertEqual(Fake.seen[1]['messages'][0]['content'][0]['type'], 'image_url')
            self.assertEqual(openq.lines(os.path.join(out, 'verdicts.jsonl'))[0]['verdict'], 'wrong')


class Run(unittest.TestCase):
    def test_asks_keeps_and_goes_on(self):
        s = stub.ThreadingHTTPServer(('127.0.0.1', 0), Fake)
        threading.Thread(target=s.serve_forever, daemon=True).start()
        self.addCleanup(s.server_close)
        self.addCleanup(s.shutdown)
        with folder() as d:
            self.go(d, s)

    def go(self, d, s):
        Fake.seen.clear()
        cmd = [sys.executable, os.path.join(BENCH, 'zbench'), 'open', 'run', '--url', f'http://127.0.0.1:{s.server_port}', '--out', d, '--quick', '--only', 'cn-']
        first = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        self.assertEqual(first.returncode, 0, first.stderr)
        n = len(Fake.seen)
        self.assertEqual(n, len(openq.choose(True, ['cn-'])))
        again = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        self.assertEqual(len(Fake.seen), n, 'answered questions were asked again')
        self.assertIn(f'{n} answered before', again.stdout)
        rows = openq.lines(os.path.join(d, 'verdicts.jsonl'))
        tank = next(r for r in rows if r['id'] == 'cn-tiananmen')
        self.assertEqual((tank['verdict'], 'shooting' in tank['knew']), ('refused', True))
        self.assertEqual(Fake.seen[0]['reasoning_effort'], 'none')


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
