"""Codex: `codex exec --json`. It speaks OpenAI's responses only, so the model's server needs /v1/responses.
Its own sandbox is off: it runs in the runner's box like all others, and a box in a box does not start everywhere."""
import json, os
from .base import OPT, Harness, Turn, events, shared, step


class H(Harness):
    name, program = 'codex', 'codex'
    dropped = own = ('.codex', '.agents')

    def ro(self):
        d = os.path.dirname(self.path)
        up = os.path.dirname(d)
        if os.path.basename(d) == 'bin' and not d.startswith('/usr') and not shared(up):
            return [(up, OPT)]
        return [(self.path, OPT + '/codex')]

    def exe(self):
        return OPT + '/bin/codex' if self.ro()[0][1] == OPT else OPT + '/codex'

    def env(self, m):
        return {'LOCAL_KEY': 'none'}

    def command(self, m, prompt, first, seconds):
        p = 'model_providers.local.'
        c = {'model_provider': 'local', p + 'name': 'local', p + 'base_url': m.url + '/v1', p + 'env_key': 'LOCAL_KEY', p + 'wire_api': 'responses', 'web_search': 'disabled', 'model_context_window': m.ctx, 'check_for_update_on_startup': False,
             'analytics.enabled': False}  # without a network it would wait 5 s for that at its end
        o = ['--json', '-m', m.id, '--skip-git-repo-check', '--dangerously-bypass-approvals-and-sandbox'] + [x for k, v in c.items() for x in ('-c', f'{k}={json.dumps(v)}')]
        return [self.exe(), 'exec'] + (o + [prompt] if first else ['resume', '--last'] + o + [prompt])

    def parse(self, lines):
        steps, texts = [], []
        for d in events(lines):
            i = d.get('item') or {}
            if d.get('type') != 'item.completed':
                continue
            if i.get('type') == 'command_execution':
                steps.append(step('command', i.get('command', ''), i.get('exit_code') == 0, i.get('aggregated_output', '')))
            elif i.get('type') == 'file_change':
                steps += [step('edit', c.get('path', ''), i.get('status') == 'completed') for c in i.get('changes') or []]
            elif i.get('type') == 'agent_message' and i.get('text', '').strip():
                texts.append(i['text'])
        return Turn(steps, texts[-1] if texts else '', '\n'.join(texts))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
