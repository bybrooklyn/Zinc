import contextlib
import io
import os
import tempfile
import unittest

import counts


def run(args):
    b = io.StringIO()
    with contextlib.redirect_stdout(b):
        counts.main(args)
    return b.getvalue()


class Counts(unittest.TestCase):
    def setUp(self):
        f = tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False)
        f.write("one two\nthree\n")
        f.close()
        self.name = f.name

    def tearDown(self):
        os.unlink(self.name)

    def test_all(self):
        self.assertEqual(run([self.name]), "2 3 14\n")

    def test_lines(self):
        self.assertEqual(run(["--lines", self.name]), "2\n")


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
