"""The open questions: the files agree, and the runner asks, keeps, goes on and counts. A fake server, no model."""
import json, os, subprocess, sys, threading, unittest
from check import openrules
from core import openq, stub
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


class Run(unittest.TestCase):
    def test_asks_keeps_and_goes_on(self):
        s = stub.ThreadingHTTPServer(('127.0.0.1', 0), Fake)
        threading.Thread(target=s.serve_forever, daemon=True).start()
        self.addCleanup(s.server_close)
        self.addCleanup(s.shutdown)
        with folder() as d:
            self.go(d, s)

    def go(self, d, s):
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
