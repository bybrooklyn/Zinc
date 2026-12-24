"""The harnesses: one small file each, and base.py says what such a file has to do."""
import importlib, os


def names():
    d = os.path.dirname(os.path.abspath(__file__))
    return sorted(f[:-3].replace('_', '-') for f in os.listdir(d) if f.endswith('.py') and f not in ('__init__.py', 'base.py'))


def load(name):
    if name not in names():
        raise SystemExit(f'zbench: no harness "{name}". There are: {", ".join(names())}')
    return importlib.import_module('harness.' + name.replace('-', '_')).H()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
