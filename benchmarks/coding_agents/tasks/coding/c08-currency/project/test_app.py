import unittest

from app.invoice import render
from app.money import fmt


class App(unittest.TestCase):
    def test_fmt(self):
        self.assertEqual(fmt(1234), "$12.34")

    def test_render(self):
        self.assertEqual(render([("tea", 250)]).splitlines()[0], "tea            $2.50")


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
