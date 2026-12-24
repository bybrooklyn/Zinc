"""stats.py: intervals. A task is the unit: its repeats are averaged first, because five runs of one task say little
about other tasks. python3 -m core.stats shows how often two equal systems are called different (it should be under 5%)."""
import math, random, statistics

# Student's t, 97.5%, for 1..30 degrees of freedom
T = (12.706, 4.303, 3.182, 2.776, 2.571, 2.447, 2.365, 2.306, 2.262, 2.228, 2.201, 2.179, 2.160, 2.145, 2.131, 2.120, 2.110, 2.101, 2.093, 2.086, 2.080, 2.074, 2.069, 2.064, 2.060, 2.056, 2.052, 2.048, 2.045, 2.042)
ENOUGH = 6  # tasks: with fewer, no difference is called proven


def t975(df):
    return T[df - 1] if df <= 30 else 1.96 + 2.5 / df


def wilson(k, n):
    """95% interval of a share k/n."""
    if not n:
        return 0.0, 1.0
    z, p = 1.96, k / n
    c, h = p + z * z / (2 * n), z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n))
    return max(0.0, (c - h) / (1 + z * z / n)), min(1.0, (c + h) / (1 + z * z / n))


def mean(values):
    """(mean, low, high) of values between 0 and 1, one for each task."""
    n = len(values)
    if not n:
        return None
    m = statistics.fmean(values)
    if n == 1:
        return m, 0.0, 1.0
    s = statistics.stdev(values)
    if s == 0:  # all alike: that is no proof that the next task is, too
        return (m, *wilson(m * n, n))
    h = t975(n - 1) * s / math.sqrt(n)
    return m, max(0.0, m - h), min(1.0, m + h)


def difference(a, b):
    """a, b: {task: mean score}. (difference a-b over the tasks both did, low, high, tasks, proven)."""
    both = sorted(set(a) & set(b))
    if len(both) < 2:
        return None
    d = [a[t] - b[t] for t in both]
    m, h = statistics.fmean(d), t975(len(d) - 1) * statistics.stdev(d) / math.sqrt(len(d))
    return m, m - h, m + h, len(d), len(d) >= ENOUGH and (m - h > 0 or m + h < 0)


def simulate(tasks, repeats, better=0.0, rounds=4000, points=6, seed=1):
    """How often a difference is called proven between two systems whose chance for a point differs by `better`."""
    rnd, hit = random.Random(seed), 0
    for _ in range(rounds):
        level = [rnd.betavariate(4, 1.3) for _ in range(tasks)]
        side = [{t: statistics.fmean(_run(rnd, p + x, points) for _ in range(repeats)) for t, p in enumerate(level)} for x in (0.0, -better)]
        hit += difference(*side)[4]
    return hit / rounds


def _run(rnd, p, points):
    p += rnd.gauss(0, 0.2)  # a run goes well or badly as a whole
    return sum(rnd.random() < p for _ in range(points)) / points


if __name__ == '__main__':
    for t, r in ((8, 2), (20, 3), (35, 5)):
        print(f'{t} tasks, {r} repeats: called different when equal {100 * simulate(t, r):.1f}%, when one is 10 points better {100 * simulate(t, r, 0.10):.0f}%, 20 points {100 * simulate(t, r, 0.20):.0f}%')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
