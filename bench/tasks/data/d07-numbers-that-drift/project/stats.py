"""Statistics for the lab's sensor logs."""
import math


def mean(xs):
    return sum(xs) / len(xs)


def variance(xs):
    """Sample variance (n - 1)."""
    n = len(xs)
    return (sum(x * x for x in xs) - sum(xs) ** 2 / n) / (n - 1)


def roots(a, b, c):
    """Real roots of a x^2 + b x + c, smallest first. a is not 0."""
    d = math.sqrt(b * b - 4 * a * c)
    return sorted([(-b - d) / (2 * a), (-b + d) / (2 * a)])


def total_energy(powers, dt):
    """Sum of power * dt over all samples."""
    e = 0.0
    for p in powers:
        e += p * dt
    return e


def decay(y0, k, t, steps):
    """y after time t for dy/dt = -k y."""
    h = t / steps
    y = y0
    for _ in range(steps):
        y += h * (-k * y)
    return y
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
