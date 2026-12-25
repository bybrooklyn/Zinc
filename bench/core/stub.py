"""stub.py: a scripted model for the runner's own tests and for trying a harness without a model.

    python3 -m core.stub PORT SCRIPT.json      (in the folder bench)

SCRIPT: [{"match": "words of the prompt", "turns": [[move, ...], ...]}], one list of moves for each message of the user.
A move: {"run": "command"} calls the harness's own command tool, {"tool": "NAME", "args": {...}} any other; {"say": "text"} ends the turn; {"die": true} breaks the
connection off and ends the server, as a crash does; {"fail": [529, "Overloaded"]} refuses the request. It speaks OpenAI chat, OpenAI responses and Anthropic messages, and
answers what Zinc asks its own server."""
import json, os, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ID = 'stub-model'


def text_of(c):
    return c if isinstance(c, str) else ''.join(x.get('text', '') for x in c or [] if isinstance(x, dict))


def history(j):
    """(texts of the user, tool results after the last one)."""
    users, results = [], 0
    for m in j.get('messages') or j.get('input') or []:
        c = m.get('content')
        if m.get('type') == 'function_call_output' or m.get('role') == 'tool':
            results += 1
        elif m.get('role') == 'user':
            r = [x for x in c if x.get('type') == 'tool_result'] if isinstance(c, list) else []
            results += len(r)
            # a harness's own notes begin with a tag; a new message can stand behind the last results
            own = [t for t in ([c] if isinstance(c, str) else [text_of([x]) for x in c or []]) if t.strip() and not t.lstrip().startswith('<')]
            if own:
                users.append('\n'.join(own))
                results = 0
    return users, results


def command_tool(j):
    """(name, argument) of the tool that runs a command."""
    for t in j.get('tools') or []:
        f = t.get('function') or t
        props = (f.get('parameters') or f.get('input_schema') or {}).get('properties') or {}
        for a in ('command', 'cmd'):
            if a in props:
                more = {k: 'x' for k in (f.get('parameters') or f.get('input_schema')).get('required', []) if k != a and props[k].get('type') == 'string'}
                return f['name'], a, props[a].get('type') == 'array', more
    return None


class Stub(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    script, zinc = [], True

    def log_message(self, *a):
        pass

    def send(self, body, kind='application/json', status=200):
        b = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path.startswith('/health'):
            return self.send({'status': 'ok', 'engine': 'zinc' if self.zinc else 'stub', 'model': ID, 'model_loaded': True, 'tokens_generated': 0})
        if self.path.startswith('/props'):
            return self.send({'model_path': '/models/' + ID, 'total_slots': 1, 'default_generation_settings': {'n_ctx': 65536, 'params': {}}})
        if self.path.startswith('/zinc/settings'):
            return self.send({'tools': {'enabled': True, 'mode': 'auto'}})
        self.send({'object': 'list', 'data': [{'id': ID, 'object': 'model', 'created': 1}]})

    def move(self, j):
        users, n = history(j)
        if not j.get('tools'):
            return {'say': 'A title'}
        for s in self.script:
            at = [i for i, u in enumerate(users) if s['match'] in u]
            if at:
                turn = s['turns'][min(len(users) - 1 - at[0], len(s['turns']) - 1)]
                return turn[min(n, len(turn) - 1)]
        return {'say': 'I do not know this task.'}

    def do_POST(self):
        j = json.loads(self.rfile.read(int(self.headers.get('Content-Length') or 0)) or b'{}')
        if 'count_tokens' in self.path:
            return self.send({'input_tokens': 10})
        if not any(self.path.startswith('/v1/' + p) for p in ('chat/completions', 'messages', 'responses')):
            return self.send({})
        m = self.move(j)
        if m.get('die'):
            self.wfile.write(b'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n')
            self.wfile.flush()
            os._exit(7)
        time.sleep(m.get('wait', 0))
        if m.get('fail'):
            return self.send({'type': 'error', 'error': {'type': 'error', 'message': m['fail'][1]}}, status=m['fail'][0])
        call = None
        if 'run' in m:
            t = command_tool(j)
            if not t:
                m = {'say': 'This harness has no command tool.'}
            else:
                call = (t[0], {**t[3], t[1]: ['bash', '-lc', m['run']] if t[2] else m['run']})
        if 'tool' in m:
            call = (m['tool'], m['args'])
        kind = self.path.split('/v1/')[1].split('?')[0].split('/')[0]
        getattr(self, 'say_' + kind)(j, m.get('say') or m.get('note') or '', call)

    def events(self, ev, named):
        self.send(b''.join((f'event: {d["type"]}\n' if named else '').encode() + b'data: ' + json.dumps(d).encode() + b'\n\n' for d in ev) + (b'' if named else b'data: [DONE]\n\n'), 'text/event-stream')

    def say_chat(self, j, text, call):
        msg = {'role': 'assistant', 'content': text}
        if call:
            msg['tool_calls'] = [{'index': 0, 'id': f'call_{time.time_ns()}', 'type': 'function', 'function': {'name': call[0], 'arguments': json.dumps(call[1])}}]
        why, use = 'tool_calls' if call else 'stop', {'prompt_tokens': 100, 'completion_tokens': 20, 'total_tokens': 120, 'prompt_tokens_details': {'cached_tokens': 60}}
        base = {'id': f'c{time.time_ns()}', 'created': 1, 'model': ID}
        if not j.get('stream'):
            return self.send({**base, 'object': 'chat.completion', 'choices': [{'index': 0, 'message': msg, 'finish_reason': why}], 'usage': use})
        base['object'] = 'chat.completion.chunk'
        self.events([{**base, 'choices': [{'index': 0, 'delta': msg, 'finish_reason': None}]}, {**base, 'choices': [{'index': 0, 'delta': {}, 'finish_reason': why}]}, {**base, 'choices': [], 'usage': use}], False)

    def say_messages(self, j, text, call):
        blocks = ([{'type': 'text', 'text': text}] if text else []) + ([{'type': 'tool_use', 'id': f'toolu_{time.time_ns()}', 'name': call[0], 'input': call[1]}] if call else [])
        why, use = 'tool_use' if call else 'end_turn', {'input_tokens': 40, 'cache_read_input_tokens': 60, 'cache_creation_input_tokens': 0, 'output_tokens': 20}
        msg = {'id': f'msg_{time.time_ns()}',  # Claude Code joins answers of one id
               'type': 'message', 'role': 'assistant', 'model': j.get('model', ID), 'content': blocks, 'stop_reason': why, 'stop_sequence': None, 'usage': use}
        if not j.get('stream'):
            return self.send(msg)
        ev = [{'type': 'message_start', 'message': {**msg, 'content': [], 'stop_reason': None, 'usage': {**use, 'output_tokens': 1}}}]
        for i, b in enumerate(blocks):
            t = b['type'] == 'text'
            ev += [{'type': 'content_block_start', 'index': i, 'content_block': {**b, 'text': ''} if t else {**b, 'input': {}}},
                   {'type': 'content_block_delta', 'index': i, 'delta': {'type': 'text_delta', 'text': b['text']} if t else {'type': 'input_json_delta', 'partial_json': json.dumps(b['input'])}}, {'type': 'content_block_stop', 'index': i}]
        self.events(ev + [{'type': 'message_delta', 'delta': {'stop_reason': why, 'stop_sequence': None}, 'usage': {'output_tokens': 20}}, {'type': 'message_stop'}], True)

    def say_responses(self, j, text, call):
        out = ([{'id': 'm1', 'type': 'message', 'status': 'completed', 'role': 'assistant', 'content': [{'type': 'output_text', 'text': text, 'annotations': []}]}] if text else []) + \
              ([{'id': 'f1', 'type': 'function_call', 'status': 'completed', 'call_id': f'call_{time.time_ns()}', 'name': call[0], 'arguments': json.dumps(call[1])}] if call else [])
        r = {'id': f'resp_{time.time_ns()}', 'object': 'response', 'created_at': 1, 'status': 'completed', 'model': ID, 'output': out, 'usage': {'input_tokens': 100, 'input_tokens_details': {'cached_tokens': 60}, 'output_tokens': 20, 'total_tokens': 120}}
        if not j.get('stream'):
            return self.send(r)
        ev = [{'type': 'response.created', 'response': {**r, 'status': 'in_progress', 'output': []}}]
        for i, o in enumerate(out):
            ev += [{'type': 'response.output_item.added', 'output_index': i, 'item': o}, {'type': 'response.output_item.done', 'output_index': i, 'item': o}]
        self.events(ev + [{'type': 'response.completed', 'response': r}], True)


def serve(port, script, zinc=True):
    class H(Stub):
        pass
    H.script, H.zinc = script, zinc
    s = ThreadingHTTPServer(('127.0.0.1', port), H)
    s.daemon_threads = True
    return s


if __name__ == '__main__':
    s = serve(int(sys.argv[1]), json.load(open(sys.argv[2])))
    print(s.server_port, flush=True)
    s.serve_forever()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
