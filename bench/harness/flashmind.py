"""Flashmind: `flsh --json -p`. ZBENCH_FLASHMIND names its program.

Its command line cannot give a second message to a session, so it takes the parts coding and care, not long."""
from .base import Harness, Turn, events, step

KIND = {'exec': 'command', 'process': 'command', 'read': 'read', 'write': 'write', 'edit': 'edit', 'delegate': 'agent'}


class H(Harness):
    name, program = 'flashmind', 'flsh'
    own = ('.config/flashmind', '.local/share/flashmind', '.local/state/flashmind')

    def env(self, m):
        return {'FLASHMIND_AUTOCOMPACT': str(m.ctx * 4 // 5)}  # it cannot learn the size of a local model's window

    def command(self, m, prompt, first, seconds):
        if not first:
            raise NotImplementedError('flsh takes one message only: leave out the long tasks')
        return [self.exe(), '-m', 'openai:' + m.id, '--base-url', m.url + '/v1', '--api-key', 'none', '--json', '-p', prompt]

    def parse(self, lines):
        steps, texts, now, open_ = [], [], '', {}
        for d in events(lines):
            t, x = d.get('type'), d.get('data')
            if t == 'text_delta':
                now += x
                continue
            if t == 'tool_start':
                open_[x['id']] = x.get('arguments') or {}
            elif t == 'tool_result':
                a = open_.pop(x['id'], {})
                steps.append(step(KIND.get(x['name'], 'other'), a.get('command') or a.get('path') or a, x.get('success'), x.get('output', '')))
            if t in ('tool_start', 'done') and now.strip():
                texts.append(now)
            if t in ('tool_start', 'done'):
                now = ''
            if t == 'done' and isinstance(x, str) and x.strip() and (not texts or texts[-1].strip() != x.strip()):
                texts.append(x)
        if now.strip():  # cut off
            texts.append(now)
        return Turn(steps, texts[-1] if texts else '', '\n'.join(texts))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
