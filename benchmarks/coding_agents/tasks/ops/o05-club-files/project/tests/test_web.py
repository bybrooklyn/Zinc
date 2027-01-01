import json
import tempfile
import threading
import unittest
import urllib.request

from club import db
from club.web import make_server


class Web(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        db.add_member(db.connect(self.dir.name), 'sam', 'oar')
        self.server = make_server(self.dir.name, 0)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f'http://127.0.0.1:{self.server.server_address[1]}'

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.dir.cleanup()

    def call(self, method, path, body=None, token=''):
        r = urllib.request.Request(self.url + path, body, {'Authorization': f'Bearer {token}'}, method=method)
        with urllib.request.urlopen(r) as a:
            return a.read()

    def test_upload_and_read_back(self):
        token = json.loads(self.call('POST', '/login', json.dumps({'name': 'sam', 'password': 'oar'}).encode()))['token']
        n = json.loads(self.call('PUT', '/upload?name=2026/form.txt', b'hello', token))['id']
        self.assertEqual(self.call('GET', f'/files/{n}', token=token), b'hello')
        self.assertEqual(self.call('GET', '/download?name=2026/form.txt', token=token), b'hello')


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
