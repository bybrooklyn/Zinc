"""machine.py: the machine and the model behind a run, without names of people, hosts or folders."""
import glob, os, platform, re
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


def alive(url):
    r = meter.get(url, '/v1/models', 20)
    return r is not None and r[0] == 200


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
