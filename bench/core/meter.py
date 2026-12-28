"""meter.py: stands between a harness and the model. It passes every byte on, counts the tokens from what the model's
server says, keeps the requests and answers, and notices when the model goes away. For a paid model it adds the key
and holds the limit. It listens on a socket file, so that a box without a network can reach it."""
import gzip, http.client, json, os, re, socketserver, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler
from . import cloud

HOP = {'connection', 'keep-alive', 'transfer-encoding', 'te', 'trailer', 'upgrade', 'proxy-connection', 'host', 'content-length', 'accept-encoding'}
SECRET = {'authorization', 'x-api-key', 'cookie', 'proxy-authorization'}
ENDS = (b'[DONE]', b'message_stop', b'response.completed', b'response.incomplete', b'"finish_reason":"', b'"finish_reason": "', b'"error"')  # an event stream without any of these broke off
ASKS = ('/messages', '/chat/completions', '/responses', '/completions')  # requests that want an answer of the model
PAID_PATHS = ('/v1/messages', '/v1/messages/count_tokens')
# All that a box reaches of a local model's server. It takes a request from this machine for its owner's, so everything
# else stays shut: stored chats, settings, files, the slots with their prompts.
READ_PATHS = ('/health', '/props', '/v1/models', '/models', '/zinc/settings', '/zinc/mcp', '/zinc/mcp/tools')
SEND_PATHS = ('/v1/messages', '/v1/messages/count_tokens', '/v1/chat/completions', '/v1/responses', '/v1/completions', '/completion', '/tokenize', '/apply-template')


def open_to_a_box(method, path):
    path = path.split('?')[0]
    if method in ('GET', 'HEAD'):
        return path in READ_PATHS or path.startswith('/v1/models/') and '..' not in path
    return method == 'POST' and path in SEND_PATHS


def connect(url, seconds):
    u = urllib.parse.urlsplit(url)
    c = http.client.HTTPSConnection if u.scheme == 'https' else http.client.HTTPConnection
    return c(u.hostname, u.port, timeout=seconds)


def get(url, path, seconds=5):
    """(status, JSON or None), or None when nobody answers."""
    try:
        c = connect(url, seconds)
        c.request('GET', path)
        r = c.getresponse()
        b = r.read()
        c.close()
    except (OSError, http.client.HTTPException):
        return None
    try:
        return r.status, json.loads(b)
    except ValueError:
        return r.status, None


def trouble(status, raw):
    """None for an answer of the model, else the status and the server's own words. Some refuse inside a stream with status 200."""
    text = raw.decode('utf-8', 'replace')
    m = re.search(r'^data:\s*(\{\s*"(?:type"\s*:\s*"error"|error").*)$', text, re.M) if status == 200 else None
    if status == 200 and not m and not re.match(r'\s*\{\s*"error"', text):
        return None
    try:
        j = json.loads(m[1] if m else text)
        e = j.get('error', j)
        text = e.get('message') or e.get('type') or text if isinstance(e, dict) else str(e)
        status = {'overloaded_error': 529, 'rate_limit_error': 429}.get(e.get('type'), status) if isinstance(e, dict) else status
    except (ValueError, AttributeError):
        pass
    return f'{status}, {" ".join(text.split())[:200] or "without a word"}'


def has_tools(body):
    try:
        return bool(json.loads(body).get('tools'))
    except (ValueError, AttributeError):
        return False


def effort(body):
    """How much thinking a request asks for, in its own word; '' when it does not say."""
    try:
        j = json.loads(body)
        return str(j.get('reasoning_effort') or (j.get('output_config') or {}).get('effort') or (j.get('reasoning') or {}).get('effort') or '')
    except (ValueError, AttributeError):
        return ''


def service_ended(why):
    """The service, not the agent, ended the work: the key, the credit, a rate limit, too much load."""
    return bool(why) and (why.startswith(('401,', '402,', '429,', '529,')) or 'credit balance' in why)


def key_refused(url, model, key):
    """Asks for the model's entry, which costs nothing. None when the key is good, else one sentence without the key."""
    k = key.get()
    try:
        c = connect(url, 30)
        c.request('GET', '/v1/models/' + model, headers={'x-api-key': k, 'anthropic-version': '2023-06-01'})
        r = c.getresponse()
        raw = r.read().replace(k.encode(), b'*' * len(k))
        c.close()
    except (OSError, http.client.HTTPException) as e:
        return f'Anthropic cannot be reached ({type(e).__name__})'
    if r.status == 200:
        return None
    if r.status in (401, 403):
        return f'Anthropic refuses the {key.source} ({trouble(r.status, raw)})'
    return f'Anthropic does not offer {model} with the {key.source} ({trouble(r.status, raw)})'


def usage(raw):
    """Tokens from an answer: OpenAI chat and responses, Anthropic messages, llama.cpp's and Zinc's timings."""
    found = []

    def walk(x):
        if isinstance(x, dict):
            for k, v in x.items():
                if k in ('usage', 'timings') and isinstance(v, dict):
                    found.append(v)
                elif k in ('response', 'message'):
                    walk(v)

    text = raw.decode('utf-8', 'replace')
    for l in ([text] if text.lstrip().startswith('{') else (l[5:] for l in text.splitlines() if l.startswith('data:'))):
        try:
            walk(json.loads(l))
        except ValueError:
            pass
    if not found:
        return None
    m = {}
    for v in found:
        for k, n in v.items():
            if isinstance(n, dict):
                for kk, nn in n.items():
                    if isinstance(nn, (int, float)):
                        m[kk] = max(m.get(kk, 0), nn)
            elif isinstance(n, (int, float)) and not isinstance(n, bool):
                m[k] = max(m.get(k, 0), n)
    if 'cache_read_input_tokens' in m or 'cache_creation_input_tokens' in m:  # Anthropic: input_tokens is the fresh part
        w1 = m.get('ephemeral_1h_input_tokens', 0)
        return {'in': m.get('input_tokens', 0), 'write5': max(0, m.get('cache_creation_input_tokens', 0) - w1), 'write1h': w1,
                'cached': m.get('cache_read_input_tokens', 0), 'out': m.get('output_tokens', 0)}
    if 'prompt_tokens' in m or 'input_tokens' in m:
        p, c = m.get('prompt_tokens', m.get('input_tokens', 0)), m.get('cached_tokens', m.get('cache_n', 0))
        return {'in': max(0, p - c), 'cached': c, 'out': m.get('completion_tokens', m.get('output_tokens', 0))}
    if 'predicted_n' in m:
        return {'in': m.get('prompt_n', 0), 'cached': m.get('cache_n', 0), 'out': m['predicted_n']}
    return None


class Meter:
    def __init__(self, url, sock, log, key=None, budget=None, note=''):
        self.url, self.sock, self.log, self.key, self.budget, self.note = url, sock, log, key, budget, note
        self.tokens = {'in': 0, 'write5': 0, 'write1h': 0, 'cached': 0, 'out': 0}
        self.requests = self.uncounted = 0
        self.dollars, self.broken, self.errors = 0.0, [], []
        self.asked = self.open = 0
        self.first = None  # the agent's first request: the thinking it asks for, the tokens of its prompt
        self.replies = []  # for each request to the model: whether it was the agent's work, and why it was refused (None: answered)
        self.lock, self.start = threading.Lock(), time.monotonic()

    def __enter__(self):
        meter = self

        class H(Handler):
            m = meter

        class S(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True

            def handle_error(self, request, address):  # no traceback: it could hold a header
                pass

        self.file = gzip.open(self.log, 'at')
        self.server = S(self.sock, H)
        threading.Thread(target=self.server.serve_forever, args=(0.05,), daemon=True).start()
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.server.server_close()
        with self.lock:
            self.file.close()
        os.unlink(self.sock)

    def settle(self, seconds=5):
        """Waits for requests that are still being booked: a harness can be gone before its last answer is counted."""
        end = time.monotonic() + seconds
        while self.open and time.monotonic() < end:
            time.sleep(0.01)

    def no_answer(self):
        """None, or why this run says nothing about the agent. A title for the chat, asked for without tools, is not its work."""
        why = [w for work, w in self.replies if work] or [w for _, w in self.replies]
        if all(why):
            return f'the model never answered ({(why or self.errors or ["not within the time limit"])[-1]})'
        return f'the model stopped to answer in the middle ({why[-1]})' if service_ended(why[-1]) else None

    def add(self, path, status, seconds, body, answer, u, dollars):
        with self.lock:
            self.requests += path.split('?')[0] not in ('/health', '/props', '/v1/models', '/models')
            if body and path.split('?')[0].endswith(ASKS) and status:
                self.replies.append((has_tools(body), trouble(status, answer)))
                if u and self.first is None and has_tools(body):
                    self.first = {'effort': effort(body), 'prompt': sum(u.get(k, 0) for k in ('in', 'write5', 'write1h', 'cached'))}
            if u:
                for k, n in u.items():
                    self.tokens[k] += n
            elif status == 200 and body and 'count_tokens' not in path:
                self.uncounted += 1
            self.dollars += dollars
            if not self.file.closed:
                self.file.write(json.dumps({'at': round(time.monotonic() - self.start - seconds, 3), 'path': path, 'status': status, 'seconds': round(seconds, 3), 'tokens': u, 'request': body.decode('utf-8', 'replace'), 'answer': answer.decode('utf-8', 'replace')}) + '\n')


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    m = None

    def address_string(self):
        return 'box'

    def log_message(self, *a):
        pass

    def refuse(self, code, text):
        b = json.dumps({'type': 'error', 'error': {'type': 'zinc_bench', 'message': text}}).encode()
        self.send_response(code)
        for k, v in (('Content-Type', 'application/json'), ('Content-Length', str(len(b))), ('x-should-retry', 'false'), ('Connection', 'close')):
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)
        self.close_connection = True

    def go(self):
        with self.m.lock:
            self.m.open += 1
        try:
            self.pass_on()
        finally:
            with self.m.lock:
                self.m.open -= 1

    def pass_on(self):
        m, t = self.m, time.monotonic()
        body = self.rfile.read(int(self.headers.get('Content-Length') or 0))
        head = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        m.asked += self.path.split('?')[0].endswith(ASKS)
        held, model, us, key = 0.0, '', False, None
        if m.key:
            head = {k: v for k, v in head.items() if k.lower() not in SECRET}
            try:
                if self.path.split('?')[0] not in PAID_PATHS or self.command != 'POST':
                    raise cloud.Refused('only messages are passed on')
                j = json.loads(body)
                model, us = j.get('model', ''), j.get('inference_geo') == 'us'
                if any(str(x.get('type', '')).startswith(('web_search', 'code_execution', 'web_fetch')) for x in j.get('tools') or []) or j.get('speed'):
                    raise cloud.Refused("the provider's own tools and fast mode are off in this benchmark")
                key = m.key.get()
                if 'count_tokens' not in self.path:
                    most = cloud.worst(model, len(body), int(j.get('max_tokens') or 0), us)
                    m.budget.hold(most)
                    held = most
            except (cloud.Refused, ValueError) as e:
                why = str(e) if isinstance(e, cloud.Refused) else 'not JSON'
                m.errors.append(why)
                return self.refuse(403, why)
            head['x-api-key'] = key
        elif not open_to_a_box(self.command, self.path):
            m.errors.append(f'kept from the model\'s server: {self.command} {self.path[:80]}')
            return self.refuse(404, 'not found')
        head['Accept-Encoding'] = 'identity'
        status, got, whole = 0, bytearray(), False
        try:
            c = connect(m.url, 3600)
            c.request(self.command, self.path, body or None, head)
            r = c.getresponse()
            status = r.status
            self.send_response(status)
            size = r.getheader('Content-Length')
            for k, v in r.getheaders():
                if k.lower() not in HOP and k.lower() not in ('set-cookie', 'date', 'server'):
                    self.send_header(k, v)
            self.send_header(*(('Content-Length', size) if size is not None else ('Transfer-Encoding', 'chunked')))
            self.end_headers()
            client = True
            while d := r.read1(65536):
                if key:
                    d = d.replace(key.encode(), b'*' * len(key))
                got += d
                try:
                    if client:
                        self.wfile.write(d if size is not None else b'%x\r\n%b\r\n' % (len(d), d))
                        self.wfile.flush()
                except OSError:  # the harness hung up: so do we, as it would have done without us
                    client = False
                    break
            whole = client and (len(got) == int(size) if size is not None else 'event-stream' not in (r.getheader('Content-Type') or '') or any(x in got[-4000:] for x in ENDS))
            if client and size is None:
                self.wfile.write(b'0\r\n\r\n')
            c.close()
            if client and not whole:
                m.broken.append('the answer broke off')
        except (OSError, http.client.HTTPException) as e:
            m.broken.append(type(e).__name__)
            self.close_connection = True
            if not status:
                try:
                    self.refuse(502, 'the model does not answer')
                except OSError:
                    pass
        finally:
            key = None
            u = usage(bytes(got)) if status == 200 else None
            dollars = 0.0
            if held:
                # nobody says what a broken answer cost: count the most it can have been
                dollars = cloud.cost(model, u, us) if u and whole else held if status in (0, 200) else 0.0
                m.budget.settle(held, dollars, model=model, run=m.note, tokens=u, whole=whole)
            if status >= 500:
                m.errors.append(f'status {status}')
            m.add(self.path, status, time.monotonic() - t, body, bytes(got), u, dollars)

    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = go
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
