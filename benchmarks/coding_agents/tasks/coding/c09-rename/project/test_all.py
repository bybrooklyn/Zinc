import importlib
import unittest


class All(unittest.TestCase):
    def test_all(self):
        self.assertEqual(sum(getattr(importlib.import_module(f"app.mod{i:02}"), f"f{i}")(i * 3) for i in range(36)), 9594)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
