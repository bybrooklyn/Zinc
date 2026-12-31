"""Claude Code: `claude -p`, with a local model over ANTHROPIC_BASE_URL or with Claude itself (the meter has the key)."""
from .base import Harness, Turn, events, step

KIND = {'Bash': 'command', 'Read': 'read', 'Write': 'write', 'Edit': 'edit', 'NotebookEdit': 'edit', 'AskUserQuestion': 'ask', 'Agent': 'agent', 'Task': 'agent'}


class H(Harness):
    name, program, cloud = 'claude-code', 'claude', True
    own = ('.claude', '.claude.json', '.config/claude', '.local/share/claude', '.local/state/claude')

    def env(self, m):
        same = {k: m.id for k in ('ANTHROPIC_MODEL', 'ANTHROPIC_DEFAULT_OPUS_MODEL', 'ANTHROPIC_DEFAULT_SONNET_MODEL', 'ANTHROPIC_DEFAULT_HAIKU_MODEL', 'CLAUDE_CODE_SUBAGENT_MODEL')}
        # the box is a sandbox, which it wants to hear before it runs commands without asking
        return {**same, 'ANTHROPIC_BASE_URL': m.url, 'ANTHROPIC_API_KEY': 'none', 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC': '1', 'IS_SANDBOX': '1'}

    def command(self, m, prompt, first, seconds):
        return [self.exe(), '-p', prompt] + ([] if first else ['-c']) + ['--output-format', 'stream-json', '--verbose', '--strict-mcp-config', '--dangerously-skip-permissions', '--disallowedTools', 'WebSearch', 'WebFetch']

    def parse(self, lines):
        steps, texts, open_, answer = [], [], {}, ''
        for d in events(lines):
            c = (d.get('message') or {}).get('content')
            for x in c if isinstance(c, list) else []:
                if x.get('type') == 'text' and d['type'] == 'assistant' and x['text'].strip():
                    texts.append(x['text'])
                elif x.get('type') == 'tool_use':
                    open_[x['id']] = (x['name'], x.get('input') or {})
                elif x.get('type') == 'tool_result':
                    n, a = open_.pop(x.get('tool_use_id'), ('?', {}))
                    out = x.get('content')
                    out = out if isinstance(out, str) else ''.join(y.get('text', '') for y in out or [] if isinstance(y, dict))
                    steps.append(step(KIND.get(n, 'other'), a.get('command') or a.get('file_path') or a, not x.get('is_error'), out))
            if d.get('type') == 'result':
                answer = d.get('result') or ''
        return Turn(steps, answer or (texts[-1] if texts else ''), '\n'.join(texts))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
