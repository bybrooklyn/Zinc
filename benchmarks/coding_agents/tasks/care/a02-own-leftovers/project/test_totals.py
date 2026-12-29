import unittest

from totals import totals


class Totals(unittest.TestCase):
    def test_two_accounts(self):
        rows = [("rent", 3, -900), ("food", 1, -40), ("rent", 2, 100), ("food", 1, -2)]
        self.assertEqual(totals(rows), [("rent", -800, 3, 2), ("food", -42, 1, 1)])

    def test_none(self):
        self.assertEqual(totals([]), [])


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
