"""machine.py: the machine and the model behind a run, without names of people, hosts or folders."""
import glob, os, platform, re, threading
from . import meter


def machine():
    def grab(path, pat):
        try:
            with open(path) as f:
                m = re.search(pat, f.read(), re.M)
            return m[1].strip() if m else ''
        except OSError:
            return ''
    gpus = [g for p in sorted(glob.glob('/proc/driver/nvidia/gpus/*/information')) if (g := grab(p, r'^Model:\s*(.+)$'))]
    kb = grab('/proc/meminfo', r'^MemTotal:\s*(\d+)')
    return {'cpu': grab('/proc/cpuinfo', r'^model name\s*:\s*(.+)$') or platform.machine(), 'threads': os.cpu_count(), 'ram_gb': round(int(kb) / 2**20) if kb else None, 'gpu': gpus, 'os': f'{platform.system()} {platform.release()}'}


def alive(url, seconds=20):
    r = meter.get(url, '/v1/models', seconds)
    return r is not None and r[0] == 200


class Watch:
    """Asks the model during a run. After `misses` in a row without an answer it is gone, and `gone` is set: some
    harnesses try again for a quarter of an hour. Without an address nothing is asked."""

    def __init__(self, url, every=10, misses=3):
        self.url, self.every, self.misses = url, every, misses
        self.gone, self.done = threading.Event(), threading.Event()

    def look(self):
        missed = 0
        while missed < self.misses and not self.done.wait(self.every):
            missed = 0 if alive(self.url, self.every) else missed + 1
        if missed >= self.misses:
            self.gone.set()

    def __enter__(self):
        if self.url:
            threading.Thread(target=self.look, daemon=True).start()
        return self

    def __exit__(self, *_):
        self.done.set()


def counter(url):
    """Zinc's count of generated tokens: a smaller one afterwards means that the server was started again in between."""
    r = meter.get(url, '/health', 20)
    n = (r[1] or {}).get('tokens_generated') if r and isinstance(r[1], dict) else None
    return n if isinstance(n, int) else None


def model(url):
    m, p, h = (meter.get(url, x, 20) for x in ('/v1/models', '/props', '/health'))
    if not m or m[0] != 200 or not (m[1] or {}).get('data'):
        return None
    p, h = (x[1] if x and isinstance(x[1], dict) else {} for x in (p, h))
    d, g = m[1]['data'][0], p.get('default_generation_settings') or {}
    return {'id': d['id'], 'ctx': g.get('n_ctx') or (d.get('meta') or {}).get('n_ctx') or 0, 'file': os.path.basename(str(p.get('model_path') or '')), 'engine': h.get('engine') or p.get('build_info') or ''}
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
