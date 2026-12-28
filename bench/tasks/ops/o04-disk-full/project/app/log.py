import time

LEVELS = {'debug': 10, 'info': 20, 'warning': 30, 'error': 40}


def settings(path='app/config.env'):
    with open(path) as f:
        return dict(l.strip().split('=', 1) for l in f if '=' in l and not l.startswith('#'))


def write(level, text, cfg=None):
    cfg = cfg or settings()
    if LEVELS[level] >= LEVELS.get(cfg.get('LOG_LEVEL', 'info'), 20):
        with open(cfg['LOG_FILE'], 'a') as f:
            f.write(f'{time.strftime("%H:%M:%S")} {level.upper()} {text}\n')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
