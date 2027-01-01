import unittest

from hall import config, pricing


class Prices(unittest.TestCase):
    def test_plain_hour(self):
        cfg = config.load("/does/not/exist")
        self.assertEqual(pricing.price(cfg, "court1", "adult", "2026-03-10 10:00", 60), 1400)


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
