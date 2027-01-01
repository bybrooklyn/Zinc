"""OpenCode: `opencode run --format json`, the model as a provider in its config, every permission given."""
from .base import Harness, Turn, events, step, write

KIND = {'bash': 'command', 'shell': 'command', 'read': 'read', 'write': 'write', 'edit': 'edit', 'apply_patch': 'edit', 'question': 'ask', 'subagent': 'agent', 'task': 'agent'}


class H(Harness):
    name, program, cloud = 'opencode', 'opencode', True
    own = ('.config/opencode', '.local/share/opencode', '.local/state/opencode', '.opencode')

    def prepare(self, home, m):
        npm, url = ('@ai-sdk/anthropic', m.url + '/v1') if m.cloud else ('@ai-sdk/openai-compatible', m.url + '/v1')
        write(home, '.config/opencode/opencode.json', {
            'provider': {'local': {'npm': npm, 'name': 'local', 'options': {'baseURL': url, 'apiKey': 'none'}, 'models': {
                m.id: {'name': m.id, 'limit': {'context': m.ctx, 'output': min(m.ctx // 2, 32000)},
                       **({'attachment': True, 'modalities': {'input': ['text', 'image'], 'output': ['text']}} if m.vision else {})}}}},
            'enabled_providers': ['local'], 'small_model': 'local/' + m.id, 'autoupdate': False, 'share': 'disabled', 'permission': {'edit': 'allow', 'bash': 'allow'}})

    def env(self, m):
        return {'OPENCODE_DISABLE_AUTOUPDATE': '1', 'OPENCODE_DISABLE_MODELS_FETCH': '1', 'OPENCODE_DISABLE_LSP_DOWNLOAD': '1'}

    def command(self, m, prompt, first, seconds):
        return [self.exe(), 'run', '--standalone', '--auto', '--format', 'json'] + ([] if first else ['-c']) + ['-m', 'local/' + m.id, prompt]

    def parse(self, lines):
        steps, texts = [], []
        for d in events(lines):
            p = d.get('part') or {}
            if d.get('type') == 'tool_use':
                s = p.get('state') or {}
                a, about = s.get('input') or {}, s.get('metadata') or {}
                code = about.get('exit', (about.get('metadata') or {}).get('exit'))  # it moved between versions
                steps.append(step(KIND.get(p.get('tool'), 'other'), a.get('command') or a.get('filePath') or a.get('path') or a, s.get('status') != 'error' and code in (0, None), s.get('output') or s.get('error') or ''))
            elif d.get('type') == 'text' and p.get('text', '').strip():
                texts.append(p['text'])
        return Turn(steps, texts[-1] if texts else '', '\n'.join(texts))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
