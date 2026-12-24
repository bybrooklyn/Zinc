"""The key and the limit of paid models, with a fake server and made-up keys. Nothing here reaches the internet."""
import http.client, json, os, socket, threading, unittest
from http.server import ThreadingHTTPServer
from tests.util import folder
from core import cloud, meter, stub

FAKE = 'sk-made-up-0123456789-for-tests-only'
ASK = {'model': 'claude-sonnet-5-5', 'max_tokens': 1000, 'stream': True, 'messages': [{'role': 'user', 'content': 'hello'}]}


class Fake(stub.Stub):
    script, seen, echo = [{'match': 'hello', 'turns': [[{'say': 'hi'}]]}], [], ''

    def do_POST(self):
        Fake.seen.append(dict(self.headers.items()))
        super().do_POST()

    def move(self, j):
        return {'say': 'your header was ' + self.headers.get('x-api-key', 'none')}  # a server that gives the key back


class Unix(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__('box')
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.connect(self.path)


class Cloud(unittest.TestCase):
    def setUp(self):
        Fake.seen.clear()
        self.s = ThreadingHTTPServer(('127.0.0.1', 0), Fake)
        threading.Thread(target=self.s.serve_forever, daemon=True).start()
        self.addCleanup(self.s.server_close)
        self.addCleanup(self.s.shutdown)

    def ask(self, d, key, limit=1.0, body=ASK, path='/v1/messages?beta=true'):
        b = cloud.Budget(limit, d + '/spent.jsonl')
        with meter.Meter(f'http://127.0.0.1:{self.s.server_port}', d + '/s', d + '/log.gz', key, b, 'test') as m:
            c = Unix(d + '/s')
            c.request('POST', path, json.dumps(body), {'x-api-key': 'none', 'Authorization': 'Bearer none', 'anthropic-version': '2023-06-01'})
            r = c.getresponse()
            text = r.read().decode()
            c.close()
        return r.status, text, m, b

    def nowhere(self, d, *texts):
        import gzip
        for root, _, names in os.walk(d):
            for n in names:
                with open(os.path.join(root, n), 'rb') as f:
                    raw = f.read()
                raw = gzip.decompress(raw) if n.endswith('.gz') else raw
                self.assertNotIn(FAKE.encode(), raw, n)
        for t in texts:
            self.assertNotIn(FAKE, t)

    def test_key_goes_into_the_header_only(self):
        env = {cloud.ENV: FAKE}
        key = cloud.Key(environ=env)
        self.assertEqual(env, {})  # nothing we start inherits it
        self.assertEqual(key.source, 'key from the variable ANTHROPIC_API_KEY')
        with folder() as d:
            os.unlink(d + '/warm') if os.path.lexists(d + '/warm') else None
            status, text, m, b = self.ask(d, key)
            self.assertEqual(status, 200)
            self.assertEqual({k.lower(): v for k, v in Fake.seen[0].items()}['x-api-key'], FAKE)
            self.assertNotIn('authorization', {k.lower() for k in Fake.seen[0]})
            self.assertIn('your header was ***', text)
            self.nowhere(d, text, repr(key), str(key), repr(vars(m)), repr(m.errors))
            self.assertEqual(m.tokens, {'in': 40, 'write5': 0, 'write1h': 0, 'cached': 60, 'out': 20})
            want = (40 * 2 + 60 * 0.10 + 20 * 10) / 1e6
            self.assertAlmostEqual(b.spent, want)
            self.assertAlmostEqual(cloud.Budget(1, d + '/spent.jsonl').spent, want, 6)  # and it is remembered

    def test_key_file(self):
        with folder() as d:
            p = d + '/key'
            for text, good in ((FAKE + '\n', True), (f'export ANTHROPIC_API_KEY="{FAKE}"\n', True), (f'# mine\nA=1\nANTHROPIC_API_KEY={FAKE}\n', True), (f'OTHER={FAKE}', True), (f'A={FAKE}\nB={FAKE}\n', False), ('', False), ('two words here', False)):
                with open(p, 'w') as f:
                    f.write(text)
                os.chmod(p, 0o600)
                key = cloud.Key(p, environ={})
                self.assertEqual(key.source, 'key from ' + p)
                if good:
                    self.assertEqual(key.get(), FAKE)
                else:
                    with self.assertRaises(cloud.Refused) as e:
                        key.get()
                    self.assertNotIn(FAKE, str(e.exception))
            with open(p, 'w') as f:
                f.write(FAKE)
            for mode in (0o640, 0o604, 0o666):
                os.chmod(p, mode)
                with self.assertRaises(cloud.Refused) as e:
                    cloud.Key(p, environ={}).get()
                self.assertIn('chmod 600', str(e.exception))
            with self.assertRaises(cloud.Refused):
                cloud.Key(d + '/none', environ={}).get()

    def test_keyring(self):
        self.assertEqual(cloud.Key(environ={}, lookup=lambda: FAKE).get(), FAKE)
        with folder() as d:
            status, text, m, _ = self.ask(d, cloud.Key(environ={}, lookup=lambda: None))
            self.assertEqual((status, Fake.seen), (403, []))
            self.assertIn('no key', text)

    def test_a_bad_key_is_not_shown(self):
        with folder() as d:
            status, text, m, _ = self.ask(d, cloud.Key(environ={cloud.ENV: FAKE + '\r\nx: y'}))
            self.assertEqual(status, 403)
            self.nowhere(d, text, repr(m.errors))

    def test_limit(self):
        with folder() as d:
            key = cloud.Key(environ={cloud.ENV: FAKE})
            status, text, m, b = self.ask(d, key, limit=0.005)  # 1000 tokens of answer alone could cost $0.01
            self.assertEqual((status, Fake.seen, b.stopped, b.spent), (403, [], True, 0))
            self.assertIn('limit', text)

    def test_refused(self):
        with folder() as d:
            key = cloud.Key(environ={cloud.ENV: FAKE})
            for body, path in (({**ASK, 'model': 'claude-unknown-9'}, '/v1/messages'), (ASK, '/v1/files'), ({**ASK, 'tools': [{'type': 'web_search_20260209', 'name': 'web_search'}]}, '/v1/messages'), ({**ASK, 'speed': 'fast'}, '/v1/messages')):
                self.assertEqual(self.ask(d, key, body=body, path=path)[0], 403)
            self.assertEqual(Fake.seen, [])

    def test_prices(self):
        self.assertAlmostEqual(cloud.cost('claude-opus-5-6', {'in': 10_000, 'cached': 40_000, 'out': 15_000}), 0.348)  # the example of the price page, without its session time
        self.assertAlmostEqual(cloud.cost('claude-haiku-5-5', {'in': 100_001}), 0.0500005)
        self.assertAlmostEqual(cloud.cost('claude-haiku-5-5', {'in': 100_000}), 0.01)


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
