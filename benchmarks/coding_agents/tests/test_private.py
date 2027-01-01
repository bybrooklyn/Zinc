"""Private tasks: never to a model elsewhere, never beside public results."""
import os, tempfile, types, unittest
from tests import util  # noqa: F401  (the path)
from core import private, runner


def task(path, hidden=True):
    return types.SimpleNamespace(private=hidden, path=path)


def system(url, paid=False):
    return types.SimpleNamespace(name='x@y', url=url, paid=paid)


class Private(unittest.TestCase):
    def test_only_a_model_on_this_machine(self):
        with tempfile.TemporaryDirectory() as d:
            for url in ('http://127.0.0.1:8080', 'http://localhost:1', 'http://[::1]:2'):
                private.guard(d, [system(url)], [task(d)])
            for s in (system('https://api.anthropic.com', True), system('http://127.0.0.1:1', True), system('http://10.0.0.7:8080'),
                      system('http://model.example:80'), system('http://127.0.0.1.example:80')):
                with self.assertRaises(private.Refused, msg=s.url):
                    private.guard(d, [system('http://127.0.0.1:1'), s], [task(d)])

    def test_the_runner_asks_before_anything_starts(self):
        with tempfile.TemporaryDirectory() as d:
            one = task(d)
            one.meta, one.id = {'language': 'python'}, 'p'
            with self.assertRaises(private.Refused):
                runner.run(d, [system('http://10.0.0.7:8080')], [one], 1, say=lambda *_: None)
            self.assertFalse(os.path.exists(d + '/setup.json'))

    def test_public_tasks_may_go_anywhere(self):
        with tempfile.TemporaryDirectory() as d:
            private.guard(d, [system('https://api.anthropic.com', True)], [task(d, False)])

    def test_alone_and_outside_git(self):
        with tempfile.TemporaryDirectory() as d:
            here = [system('http://127.0.0.1:1')]
            with self.assertRaises(private.Refused):
                private.guard(d, here, [task(d), task(d, False)])
            os.makedirs(f'{d}/runs/s/t/1')
            with open(f'{d}/runs/s/t/1/result.json', 'w') as f:
                f.write('{"private": false}')
            with self.assertRaises(private.Refused):
                private.guard(d, here, [task(d)])
        with self.assertRaises(private.Refused):
            private.guard(os.path.dirname(os.path.abspath(__file__)) + '/out', here, [task('/tmp')])


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
