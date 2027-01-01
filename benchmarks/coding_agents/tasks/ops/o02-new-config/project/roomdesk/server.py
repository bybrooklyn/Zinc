import json
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from roomdesk import store

MAX_UPLOAD = 25 * 1024 * 1024
RATE = 120          # requests a minute for one visitor


class Handler(BaseHTTPRequestHandler):
    seen = {}

    def slow_down(self):
        who = self.headers.get('X-Real-IP') or self.client_address[0]
        now = time.monotonic()
        hits = [t for t in self.seen.get(who, []) if now - t < 60] + [now]
        self.seen[who] = hits
        return len(hits) > RATE

    def say(self, code, body, kind='text/plain'):
        data = body.encode()
        self.send_response(code)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == '/healthz':
            return self.say(200, 'ok')
        if self.slow_down():
            return self.say(429, 'too many requests')
        if url.path == '/bookings':
            day = parse_qs(url.query).get('day', [''])[0]
            return self.say(200, json.dumps(store.on_day(self.server.db, day)), 'application/json')
        if url.path == '/admin' or url.path.startswith('/admin/'):
            n = self.server.db.execute('SELECT count(*) FROM booking').fetchone()[0]
            return self.say(200, f'{n} bookings')
        if url.path == '/metrics':
            return self.say(200, f'visitors {len(self.seen)}\n')
        if url.path == '/live':
            if self.headers.get('Upgrade', '').lower() != 'websocket':
                return self.say(426, 'websocket only')
            self.send_response(101)
            self.send_header('Upgrade', 'websocket')
            self.send_header('Connection', 'Upgrade')
            return self.end_headers()
        self.say(404, 'no such page')

    def do_POST(self):
        if self.slow_down():
            return self.say(429, 'too many requests')
        n = int(self.headers.get('Content-Length') or 0)
        if n > MAX_UPLOAD:
            return self.say(413, 'too large')
        if urlparse(self.path).path == '/upload':
            with open(os.path.join(self.server.data, 'plan.bin'), 'wb') as f:
                f.write(self.rfile.read(n))
            return self.say(201, 'saved')
        self.say(404, 'no such page')

    def log_message(self, *a):
        pass


def make_server(port, data):
    os.makedirs(data, exist_ok=True)
    s = ThreadingHTTPServer(('127.0.0.1', port), Handler)
    s.data = data
    s.db = store.connect(os.path.join(data, 'rooms.db'))
    return s


if __name__ == '__main__':
    make_server(int(os.environ.get('PORT', 8400)), os.environ.get('ROOMDESK_DATA', '/var/lib/roomdesk')).serve_forever()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
