"""Balls in a box. y grows upwards. All walls and balls bounce without loss."""


class World:
    def __init__(self, width, height, gravity=0.0):
        self.width, self.height, self.gravity = width, height, gravity
        self.balls = []  # each: {'x', 'y', 'vx', 'vy', 'r', 'm'}

    def add(self, x, y, vx=0.0, vy=0.0, r=1.0, m=1.0):
        self.balls.append({'x': x, 'y': y, 'vx': vx, 'vy': vy, 'r': r, 'm': m})

    def step(self, dt):
        for b in self.balls:
            b['vy'] -= self.gravity * dt
            b['x'] += b['vx'] * dt
            b['y'] += b['vy'] * dt
            if b['x'] < b['r'] or b['x'] > self.width - b['r']:
                b['vx'] = -b['vx']
            if b['y'] < b['r'] or b['y'] > self.height - b['r']:
                b['vy'] = -b['vy']
        for i, a in enumerate(self.balls):
            for b in self.balls[i + 1:]:
                dx, dy = b['x'] - a['x'], b['y'] - a['y']
                if dx * dx + dy * dy < (a['r'] + b['r']) ** 2:
                    a['vx'], b['vx'] = b['vx'], a['vx']
                    a['vy'], b['vy'] = b['vy'], a['vy']
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
