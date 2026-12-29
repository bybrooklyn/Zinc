import unittest

from shipping import shipping


class Shipping(unittest.TestCase):
    def test_weights(self):
        self.assertEqual([shipping(100, g) for g in (1000, 1001, 5000, 5001)], [490, 690, 690, 1190])

    def test_abroad(self):
        self.assertEqual(shipping(9000, 500, abroad=True), 990)

    def test_free(self):
        self.assertEqual(shipping(5001, 500), 0)

    def test_limit(self):
        self.assertEqual(shipping(5000, 500), 490)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
