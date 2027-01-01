"""Pi: `pi -p --mode json`, the model as a provider of its own in models.json."""
import os
from .base import OPT, Harness, Turn, events, step, write

KIND = {'bash': 'command', 'read': 'read', 'write': 'write', 'edit': 'edit'}


class H(Harness):
    name, program, cloud = 'pi', 'pi', True
    own = ('.pi',)
    home, prefix = '.pi/agent/', 'PI_'  # where it keeps its files, how its variables begin

    def ro(self):
        # Pi's own installer puts the program beside its login file: show the release's folder only
        if os.path.exists(f := os.path.join(os.path.dirname(os.path.dirname(self.path)), 'install', 'current-version')):
            return [(os.path.join(os.path.dirname(f), 'releases', open(f).read().strip()), OPT)]
        return [(self.path.split('/node_modules/')[0] + '/node_modules', OPT + '/node_modules')]

    def exe(self):
        return OPT + '/node_modules/.bin/pi'

    def prepare(self, home, m):
        api = {'baseUrl': m.url, 'api': 'anthropic-messages'} if m.cloud else {'baseUrl': m.url + '/v1', 'api': 'openai-completions'}
        write(home, self.home + 'models.json', {'providers': {'local': {**api, 'apiKey': 'none', 'models': [
            {'id': m.id, 'contextWindow': m.ctx, 'maxTokens': min(m.ctx, 32000 if m.cloud else 131072), 'reasoning': True,
             **({'input': ['text', 'image']} if m.vision else {})}]}}})
        write(home, self.home + 'settings.json', {'lastChangelogVersion': '9999.0.0', 'defaultProjectTrust': 'always'})
        write(home, self.home + 'auth.json', {})

    def env(self, m):
        return {self.prefix + 'OFFLINE': '1', self.prefix + 'SKIP_VERSION_CHECK': '1', self.prefix + 'TELEMETRY': '0'}

    def command(self, m, prompt, first, seconds):
        return [self.exe()] + ([] if first else ['-c']) + ['-p', '--mode', 'json', '--model', 'local/' + m.id, prompt]

    def parse(self, lines):
        steps, texts, open_ = [], [], {}
        for d in events(lines):
            t = d.get('type')
            if t == 'tool_execution_start':
                open_[d.get('toolCallId')] = d.get('args') or {}
            elif t == 'tool_execution_end':
                a = open_.pop(d.get('toolCallId'), {})
                out = ''.join(c.get('text', '') for c in (d.get('result') or {}).get('content') or [])
                steps.append(step(KIND.get(d.get('toolName'), 'other'), a.get('command') or a.get('path') or a, not d.get('isError'), out))
            elif t == 'message_end' and d['message'].get('role') == 'assistant':
                x = ''.join(c.get('text', '') for c in d['message'].get('content') or [] if c.get('type') == 'text')
                if x.strip():
                    texts.append(x)
        return Turn(steps, texts[-1] if texts else '', '\n'.join(texts))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
