import unittest

from app import order_line


class App(unittest.TestCase):
    def test_line(self):
        self.assertEqual(order_line({"from": "a@example.org", "article": "tea", "count": 2}), "a@example.org;tea;2")


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
