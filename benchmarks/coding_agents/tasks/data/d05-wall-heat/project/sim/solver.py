"""Forward stepping of the heat equation, cell by cell."""


def face_k(a, b):
    return 0.5 * (a + b)


def step(c, T, dt):
    n = len(T)
    new = T[:]
    for i in range(n):
        gain = 0.0
        if i > 0:
            gain += face_k(c.k[i - 1], c.k[i]) * (T[i - 1] - T[i]) / (0.5 * (c.dx[i - 1] + c.dx[i]))
        elif c.left['type'] == 'fixed':
            gain += c.k[i] * (c.left['temp'] - T[i]) / (0.5 * c.dx[i])
        if i < n - 1:
            gain += face_k(c.k[i], c.k[i + 1]) * (T[i + 1] - T[i]) / (0.5 * (c.dx[i] + c.dx[i + 1]))
        elif c.right['type'] == 'fixed':
            gain += c.k[i] * (c.right['temp'] - T[i]) / (0.5 * c.dx[i])
        new[i] = T[i] + dt * gain / (c.cap[i] * c.dx[i])
    # insulated ends: no gradient at the wall
    if c.left['type'] == 'insulated' and n > 1:
        new[0] = new[1]
    if c.right['type'] == 'insulated' and n > 1:
        new[-1] = new[-2]
    return new


def simulate(c):
    """-> [(time_s, temperatures)] for the times that the case asks for."""
    T = c.start[:]
    now = 0.0
    frames = []
    for t in c.times:
        for _ in range(int((t - now) / c.dt)):
            T = step(c, T, c.dt)
        now = t
        frames.append((t, T))
    return frames
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
