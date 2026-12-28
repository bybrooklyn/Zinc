"""Reads a case file and lays the cells out. Cell values sit in the middle of each cell."""
import json
import os

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class Case:
    pass


def materials():
    with open(os.path.join(HERE, 'materials.json')) as f:
        return json.load(f)


def load(path):
    with open(path) as f:
        d = json.load(f)
    mats = materials()
    c = Case()
    c.name = d.get('name', os.path.basename(path))
    c.x, c.dx, c.k, c.cap, c.start = [], [], [], [], []
    edge = 0.0
    for layer in d['layers']:
        m = mats[layer['material']]
        n = layer['cells']
        dx = layer['thickness'] / n
        for i in range(n):
            c.x.append(edge + (i + 0.5) * dx)
            c.dx.append(dx)
            c.k.append(m['k'])                    # W/mK
            c.cap.append(m['rho'] * m['c'])       # J/m3K
            c.start.append(float(layer.get('initial', d.get('initial', 10.0))))
        edge += layer['thickness']
    c.left, c.right = d['left'], d['right']
    c.dt = float(d.get('dt', 10.0))
    c.times = [float(t) for t in d['output_times']]
    return c
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
