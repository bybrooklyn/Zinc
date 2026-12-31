"""mini: the plainest agent there can be, one tool that runs a command, in a loop. A yardstick for what a harness adds,
and what the runner's own tests use. It keeps its conversation in HOME."""
import json, os, sys

if __name__ != '__main__':
    from .base import OPT, Harness, Turn, events, step

    class H(Harness):
        name = program = 'mini'
        own = ('.mini.json',)

        def __init__(self):
            self.path = os.path.abspath(__file__)

        def exe(self):
            return OPT + '/mini'

        def version(self):
            return ['echo', 'mini 1']

        def command(self, m, prompt, first, seconds):
            return ['python3', self.exe(), m.url, m.id, 'new' if first else 'go on', prompt]

        def parse(self, lines):
            steps, texts = [], []
            for d in events(lines):
                if 'command' in d:
                    steps.append(step('command', d['command'], d['code'] == 0, d['output']))
                elif d.get('text', '').strip():
                    texts.append(d['text'])
            return Turn(steps, texts[-1] if texts else '', '\n'.join(texts))
else:
    import subprocess, urllib.request
    url, model, how, prompt = sys.argv[1:5]
    book = os.path.expanduser('~/.mini.json')
    talk = json.load(open(book)) if how == 'go on' else [{'role': 'system', 'content': 'You are a coding agent in the folder ' + os.getcwd() + '. Work with the tool; when the task is done, answer with a short report.'}]
    talk.append({'role': 'user', 'content': prompt})
    tool = {'type': 'function', 'function': {'name': 'bash', 'description': 'Runs a shell command in the project folder.', 'parameters': {'type': 'object', 'properties': {'command': {'type': 'string'}}, 'required': ['command']}}}
    while True:
        q = urllib.request.Request(url + '/v1/chat/completions', json.dumps({'model': model, 'messages': talk, 'tools': [tool]}).encode(), {'Content-Type': 'application/json'})
        m = json.load(urllib.request.urlopen(q, timeout=3600))['choices'][0]['message']
        talk.append({k: v for k, v in m.items() if k in ('role', 'content', 'tool_calls') and v})
        print(json.dumps({'text': m.get('content') or ''}), flush=True)
        for c in m.get('tool_calls') or []:
            try:
                cmd = json.loads(c['function']['arguments'])['command']
                r = subprocess.run(['bash', '-c', cmd], capture_output=True, text=True, errors='replace', timeout=300, stdin=subprocess.DEVNULL)
                code, out = r.returncode, r.stdout + r.stderr
            except Exception as e:
                cmd, code, out = c['function']['arguments'], 1, f'{type(e).__name__}: {e}'
            print(json.dumps({'command': cmd, 'code': code, 'output': out[-20000:]}), flush=True)
            talk.append({'role': 'tool', 'tool_call_id': c['id'], 'content': f'exit {code}\n{out[-20000:]}'})
        if not m.get('tool_calls'):
            break
    json.dump(talk, open(book, 'w'))
