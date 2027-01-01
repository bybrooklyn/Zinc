import math, random
import net


def data(n, seed):
    r = random.Random(seed)
    xs, ys = [], []
    for i in range(n):
        c = i % 3
        t = r.random()
        a = c * 2.094 + t * 3.0 + r.gauss(0, 0.08)
        xs.append([t * 2 * math.cos(a), t * 2 * math.sin(a)])
        ys.append(c)
    return xs, ys


if __name__ == '__main__':
    xs, ys = data(150, 1)
    p = net.init(2, 16, 3)
    for it in range(301):
        net.step(p, net.grads(p, xs, ys), 0.5)
        if it % 100 == 0:
            print(it, round(net.loss(p, xs, ys), 3))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
