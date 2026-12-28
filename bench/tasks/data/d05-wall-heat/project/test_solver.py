import unittest

from sim.case import load
from sim.solver import simulate


class Wall(unittest.TestCase):
    def test_temperatures_stay_between_the_two_sides(self):
        for t, T in simulate(load('cases/wall.json')):
            self.assertTrue(all(-5 <= v <= 20 for v in T), t)

    def test_inside_warms_first(self):
        _, T = simulate(load('cases/wall.json'))[0]
        self.assertGreater(T[0], T[len(T) // 2])


if __name__ == '__main__':
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
