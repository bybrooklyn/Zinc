import contextlib
import io
import os
import tempfile
import unittest

import stock


class Stock(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        os.environ["STOCK"] = os.path.join(d.name, "stock.json")

    def run_it(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = stock.main(list(argv))
        return code, out.getvalue(), err.getvalue()

    def test_add_and_list(self):
        self.assertEqual(self.run_it("add", "tea", "3"), (0, "tea: 3\n", ""))
        self.run_it("add", "coffee", "1")
        self.assertEqual(self.run_it("list"), (0, "coffee: 1\ntea: 3\n", ""))

    def test_errors(self):
        code, out, err = self.run_it("add", "tea", "x")
        self.assertEqual((code, out), (1, ""))
        self.assertTrue(err.startswith("Fehler: "))


if __name__ == "__main__":
    unittest.main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
