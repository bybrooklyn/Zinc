import unittest

from dupes import group, nearest, window


class Dupes(unittest.TestCase):
    def test_group(self):
        self.assertEqual(group(["a 1", "b", "A  2", "", "b", "b", " "]), [("b", [1, 4, 5]), ("a <n>", [0, 2])])

    def test_window(self):
        self.assertEqual(window(["x 1", "x 2", "y", "x 3"], 2), [0, 1, 0, 1])

    def test_nearest(self):
        self.assertEqual(nearest(["x", "y", "X", "x"]), [2, None, 1, 1])


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
