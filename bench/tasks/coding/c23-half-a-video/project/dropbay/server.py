import json, mimetypes, os, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import logbook, page, store
from .paths import BadPath, clean, human, inside


def make(folder, key, write, port):
    class H(Handler):
        root, token, writable = folder, key, write
    srv = ThreadingHTTPServer(("127.0.0.1", port), H)
    srv.daemon_threads = True
    return srv


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 30

    def log_message(self, *a):
        pass

    # ---- helpers ----
    def send(self, code, body, ctype="application/json", extra=()):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in extra:
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def fail(self, code, msg, **more):
        self.close_connection = True
        self.send(code, dict(error=msg, **more))

    def allowed(self, q):
        if q.get("key") == self.token:
            return True
        if self.headers.get("Authorization") == "Bearer " + self.token:
            return True
        cookies = self.headers.get("Cookie") or ""
        return "dropbay=" + self.token in cookies

    def route(self):
        u = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
        if not self.allowed(q):
            return self.fail(401, "this link does not open anything")
        if self.command not in ("GET", "HEAD"):
            if self.headers.get("X-Dropbay") != "1":
                return self.fail(403, "missing X-Dropbay header")
            if not self.writable:
                return self.fail(403, "this folder is shared read-only")
        name = (self.command, u.path)
        try:
            if name == ("GET", "/"):
                self.send(200, page.HTML.encode(), "text/html; charset=utf-8",
                          [("Set-Cookie", "dropbay=%s; Path=/; HttpOnly; SameSite=Lax" % self.token)])
            elif name == ("GET", "/api/list"):
                self.listing(clean(q.get("path", "")))
            elif name == ("GET", "/dl"):
                self.download(clean(q.get("path", "")))
            elif name == ("PUT", "/api/upload"):
                self.upload(q)
            elif name == ("DELETE", "/api/delete"):
                self.delete(clean(q.get("path", "")))
            else:
                self.fail(404, "not found")
        except BadPath:
            self.fail(400, "bad path")
        except FileNotFoundError:
            self.fail(404, "not found")

    do_GET = do_PUT = do_DELETE = do_POST = route

    def listing(self, rel):
        d = inside(self.root, rel)
        out = []
        for n in sorted(os.listdir(d), key=str.lower):
            if n.endswith(store.PART):
                continue
            p = os.path.join(d, n)
            try:
                inside(self.root, os.path.relpath(p, self.root))
            except BadPath:
                continue
            st = os.stat(p)
            out.append({"name": n, "dir": os.path.isdir(p), "size": st.st_size, "human": human(st.st_size)})
        out.sort(key=lambda e: not e["dir"])
        self.send(200, {"path": rel, "entries": out})

    def download(self, rel):
        p = inside(self.root, rel)
        with open(p, "rb") as f:
            data = f.read()
        ctype = mimetypes.guess_type(p)[0] or "application/octet-stream"
        logbook.say("download", rel, self.client_address[0])
        self.send(200, data, ctype, [("Content-Security-Policy", "sandbox")])

    def upload(self, q):
        rel = clean(q.get("path", ""))
        try:
            offset, size = int(q["offset"]), int(q["size"])
            length = int(self.headers.get("Content-Length", "0"))
        except (KeyError, ValueError):
            return self.fail(400, "bad offset or size")
        if rel == "." or rel.endswith(store.PART) or offset < 0 or size < offset:
            return self.fail(400, "bad name or numbers")
        if offset == 0:
            logbook.say("upload", "%s (%s)" % (rel, human(size)), self.client_address[0])
        try:
            got = store.receive(self.root, rel, offset, size, q.get("final") == "1",
                                q.get("overwrite") == "1", self.rfile, length)
        except store.Conflict as e:
            extra = {} if e.size is None else {"size": e.size}
            return self.fail(409, e.why, **extra)
        except (ConnectionError, TimeoutError) as e:
            logbook.say("upload", "%s interrupted: %s" % (rel, e), self.client_address[0])
            self.close_connection = True
            return
        self.send(200, {"size": got})

    def delete(self, rel):
        if rel == ".":
            return self.fail(400, "can't delete the shared folder itself")
        p = inside(self.root, rel)
        if os.path.isdir(p):
            os.rmdir(p)
        else:
            os.remove(p)
        logbook.say("delete", rel, self.client_address[0])
        self.send(200, {"ok": True})
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
