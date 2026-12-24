import unittest
from textutil import slugify, wrap


class TextUtil(unittest.TestCase):
    def test_slug_basic(self):
        self.assertEqual(slugify("Hello World"), "hello-world")

    def test_slug_runs(self):
        self.assertEqual(slugify("a  --  b!!c"), "a-b-c")

    def test_slug_edges(self):
        self.assertEqual(slugify("  ?x? "), "x")

    def test_wrap_exact(self):
        self.assertEqual(wrap("aaa bbb ccc", 7), ["aaa bbb", "ccc"])

    def test_wrap_long(self):
        self.assertEqual(wrap("a verylongword b", 4), ["a", "verylongword", "b"])

    def test_wrap_empty(self):
        self.assertEqual(wrap("", 5), [])


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
