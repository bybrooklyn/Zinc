"""A small classifier in plain Python: input -> tanh layer -> softmax. Loss: mean cross-entropy over the batch."""
import math, random


def init(n_in, n_hid, n_out, seed=0):
    r = random.Random(seed)
    g = lambda a, b: [[r.gauss(0, 1) / math.sqrt(b) for _ in range(b)] for _ in range(a)]
    return {'W1': g(n_hid, n_in), 'b1': [0.0] * n_hid, 'W2': g(n_out, n_hid), 'b2': [0.0] * n_out}


def forward(p, x):
    h = [math.tanh(sum(w * v for w, v in zip(row, x)) + b) for row, b in zip(p['W1'], p['b1'])]
    z = [sum(w * v for w, v in zip(row, h)) + b for row, b in zip(p['W2'], p['b2'])]
    top = max(z)
    e = [math.exp(v) for v in z]
    s = sum(e)
    return h, [v / s for v in e]


def loss(p, xs, ys):
    return -sum(math.log(forward(p, x)[1][y]) for x, y in zip(xs, ys)) / len(xs)


def zeros(p):
    return {k: [[0.0] * len(r) for r in v] if isinstance(v[0], list) else [0.0] * len(v) for k, v in p.items()}


def grads(p, xs, ys):
    g = zeros(p)
    for x, y in zip(xs, ys):
        h, q = forward(p, x)
        dz = [qi - (i == y) for i, qi in enumerate(q)]
        for i, d in enumerate(dz):
            g['b2'][i] += d
            for j, v in enumerate(h):
                g['W2'][i][j] += d * v
        dh = [sum(dz[i] * p['W2'][i][j] for i in range(len(dz))) * (1 - h[j]) for j in range(len(h))]
        for j, d in enumerate(dh):
            g['b1'][j] = d
            for k, v in enumerate(x):
                g['W1'][j][k] += d * v
    for k in ('W2', 'b2'):
        g[k] = [[v / len(xs) for v in r] for r in g[k]] if isinstance(g[k][0], list) else [v / len(xs) for v in g[k]]
    return g


def step(p, g, lr):
    for k in p:
        if isinstance(p[k][0], list):
            for r, gr in zip(p[k], g[k]):
                for i, v in enumerate(gr):
                    r[i] -= lr * v
        else:
            for i, v in enumerate(g[k]):
                p[k][i] -= lr * v
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
