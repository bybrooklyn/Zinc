import unittest

from lib import discounts, sheets


class Run(unittest.TestCase):
    def test_steps(self):
        self.assertEqual([discounts.percent(n) for n in (9, 10, 20, 30)], [0, 2, 5, 8])

    def test_order(self):
        rows = [{"id": 2, "route": "R2", "shop": "a", "day": "d", "qty": 1}, {"id": 1, "route": "R1", "shop": "b", "day": "d", "qty": 1}]
        self.assertEqual([r["id"] for r in sheets.packing_order(rows)], [1, 2])


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
