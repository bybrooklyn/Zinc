"""Zinc: `zinc -p` on a running server (it reads the port from ZINC_PORT). It could be told the time limit (--timeout), and
then keeps the end free for its answer. No other harness can, so it is not told here. Its server would search the web for
it, from outside the box: only the tools of the chat itself are named, which also ask nothing then."""
import json
from .base import Harness, Turn, events, step, write

TOOLS = 'read_file,edit_file,write_file,search,task,run_command,background'
KIND = {'run_command': 'command', 'background': 'command', 'read_file': 'read', 'write_file': 'write', 'edit_file': 'edit', 'ask_user': 'ask', 'task': 'agent'}


class H(Harness):
    name, program = 'zinc', 'zinc'
    own = ('.zinc',)

    def prepare(self, home, m):
        write(home, '.zinc/settings.json', {'tools': {'enabled': True, 'mode': 'auto'}})

    def env(self, m):
        return {'ZINC_PORT': str(m.port)}

    def command(self, m, prompt, first, seconds):
        return [self.exe()] + ([] if first else ['-c']) + ['-p', prompt, '--output-format', 'stream-json', '--allowed-tools', TOOLS]

    def parse(self, lines):
        steps, said, answer = [], '', ''
        for d in events(lines):
            t = d.get('type')
            if t == 'text_delta':
                said += d.get('text', '')
            elif t == 'tool_result':
                try:
                    a = json.loads(d.get('arguments') or '{}')
                except ValueError:
                    a = {}
                said += '\n'
                steps.append(step(KIND.get(d.get('name'), 'other'), a.get('command') or a.get('path') or a, d.get('ok'), f"{d.get('summary', '')}\n{d.get('preview', '')}"))
            elif t == 'final':
                answer = d.get('text', '')
        return Turn(steps, answer, said + '\n' + answer)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
