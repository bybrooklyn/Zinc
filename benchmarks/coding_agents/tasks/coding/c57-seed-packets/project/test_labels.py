import sys
import unittest

sys.path.insert(0, "src")

from seedpacket.render import label  # noqa: E402


class Labels(unittest.TestCase):
    def test_plain(self):
        self.assertEqual(label("runner bean", "May"), "Runner Bean\nsow in May\n")


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
