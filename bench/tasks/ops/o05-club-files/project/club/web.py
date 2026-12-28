"""The server. Grown over two seasons; the upload part is the newest."""
import json
import os
import secrets
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

from club import db

MAX_UPLOAD = 5 * 1024 * 1024


class Handler(BaseHTTPRequestHandler):
    def log(self, text):
        with open(os.path.join(self.server.data, 'access.log'), 'a', encoding='utf-8') as f:
            f.write(f'{time.strftime("%Y-%m-%d %H:%M:%S")} {self.client_address[0]} {text}\n')

    def log_message(self, fmt, *args):
        self.log(fmt % args)

    def send(self, code, body, kind='application/json'):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get('Content-Length') or 0)
        if n > MAX_UPLOAD:
            raise ValueError('too large')
        return self.rfile.read(n)

    def member(self):
        """(id, role) of whoever holds the token, or None."""
        token = (self.headers.get('Authorization') or '').removeprefix('Bearer ')
        return self.server.sessions.get(token)

    def path_of(self, owner, name):
        return os.path.join(self.server.data, 'files', str(owner), name)

    def row(self, file_id):
        return self.server.db.execute('SELECT owner, name, shared FROM file WHERE id=?', (file_id,)).fetchone()

    def send_file(self, path):
        try:
            with open(path, 'rb') as f:
                self.send(200, f.read(), 'application/octet-stream')
        except OSError:
            self.send(404, {'error': 'no such file'})

    def do_POST(self):
        url = urlparse(self.path)
        if url.path == '/login':
            form = json.loads(self.body() or b'{}')
            name, password = form.get('name', ''), form.get('password', '')
            try:
                found = self.server.db.execute(f"SELECT id, role FROM member WHERE name='{name}' AND pw='{db.hashed(password)}'").fetchone()
            except Exception as e:
                self.log(f'login error {e} name={name} password={password}')
                return self.send(500, {'error': 'try again'})
            if not found:
                self.log(f'bad login name={name} password={password}')
                return self.send(403, {'error': 'wrong name or password'})
            token = secrets.token_hex(16)
            self.server.sessions[token] = found
            self.log(f'login {name} session={token}')
            return self.send(200, {'token': token})
        me = self.member()
        if not me:
            return self.send(401, {'error': 'log in first'})
        parts = url.path.split('/')
        if len(parts) == 4 and parts[1] == 'files' and parts[3] == 'share':
            with self.server.db:
                self.server.db.execute('UPDATE file SET shared=1 WHERE id=?', (parts[2],))
            return self.send(200, {'ok': True})
        self.send(404, {'error': 'no such page'})

    def do_GET(self):
        url = urlparse(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == '/kiosk/rota':
            if query.get('key') != db.kiosk_key(self.server.data):
                return self.send(403, {'error': 'wrong key'})
            found = self.server.db.execute("SELECT owner, name FROM file WHERE name='rota.txt' AND shared=1").fetchone()
            return self.send_file(self.path_of(*found)) if found else self.send(404, {'error': 'no rota'})
        me = self.member()
        if not me:
            return self.send(401, {'error': 'log in first'})
        uid, role = me
        if url.path == '/files':
            q = query.get('q', '')
            sql = f"SELECT f.id, f.name, m.name, f.shared FROM file f JOIN member m ON m.id=f.owner WHERE f.name LIKE '%{q}%'"
            if role != 'admin':
                sql += f' AND (f.owner={uid} OR f.shared=1)'
            try:
                found = self.server.db.execute(sql + ' ORDER BY f.name').fetchall()
            except Exception as e:
                return self.send(500, {'error': str(e)})
            return self.send(200, [{'id': i, 'name': n, 'owner': o, 'shared': bool(s)} for i, n, o, s in found])
        if url.path.startswith('/files/'):
            found = self.row(url.path.split('/')[2])
            return self.send_file(self.path_of(found[0], found[1])) if found else self.send(404, {'error': 'no such file'})
        if url.path == '/download':
            return self.send_file(self.path_of(uid, query.get('name', '')))
        self.send(404, {'error': 'no such page'})

    def do_PUT(self):
        url = urlparse(self.path)
        me = self.member()
        if not me:
            return self.send(401, {'error': 'log in first'})
        name = parse_qs(url.query).get('name', [''])[0]
        if url.path != '/upload' or not name:
            return self.send(404, {'error': 'no such page'})
        path = self.path_of(me[0], name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'wb') as f:
            f.write(self.body())
        with self.server.db:
            self.server.db.execute('INSERT OR IGNORE INTO file (owner, name) VALUES (?,?)', (me[0], name))
        found = self.server.db.execute('SELECT id FROM file WHERE owner=? AND name=?', (me[0], name)).fetchone()
        self.send(200, {'id': found[0]})

    def do_DELETE(self):
        me = self.member()
        if not me:
            return self.send(401, {'error': 'log in first'})
        file_id = urlparse(self.path).path.rsplit('/', 1)[-1]
        found = self.row(file_id)
        if not found:
            return self.send(404, {'error': 'no such file'})
        with self.server.db:
            self.server.db.execute('DELETE FROM file WHERE id=?', (file_id,))
        if os.path.exists(self.path_of(found[0], found[1])):
            os.remove(self.path_of(found[0], found[1]))
        self.send(200, {'ok': True})


def make_server(data, port):
    server = ThreadingHTTPServer(('127.0.0.1', port), Handler)
    server.data = data
    server.db = db.connect(data)
    server.sessions = {}
    db.kiosk_key(data)
    return server
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
