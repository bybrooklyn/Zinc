import unittest

from tally.count import words
from tally.errors import missing


class Tally(unittest.TestCase):
    def test_words(self):
        self.assertEqual(words("a well-known fact, isn't it"), 5)

    def test_missing(self):
        self.assertEqual(missing("x"), "tally: cannot find the file 'x', plese check the path")


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
