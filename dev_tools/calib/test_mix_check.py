"""mix_check's 13-gram rule against the eval's (src/app/commands/eval/ngram.zig): ASCII words, lowercased.
(run: python3 dev_tools/calib/test_mix_check.py)"""
import gzip, io, os, sys, tempfile, unittest
from contextlib import redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mix_check
from mix_check import N, grams, main, text_of


def words(n, start=0):
    return " ".join(f"w{i}" for i in range(start, start + n))


class T(unittest.TestCase):
    def test_grams_edges(self):
        self.assertEqual(grams(b""), set())
        self.assertEqual(grams(words(12).encode()), set())  # one short of a 13-gram
        self.assertEqual(len(grams(words(13).encode())), 1)
        self.assertEqual(len(grams(words(20).encode())), 8)
        # case folds, punctuation splits, digits stay in words
        self.assertEqual(grams(b" ".join([b"W0"] * 13)), grams(b" ".join([b"w0"] * 13)))
        self.assertEqual(grams(b"a-b " * 13), grams(b"a b " * 13))
        self.assertEqual(grams("café ".encode() + words(12).encode()),
                         grams(b"caf " + words(12).encode()))  # non-ASCII bytes separate words

    def test_text_of(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "a.txt")
            open(p, "wb").write(b"hi")
            self.assertEqual(text_of(p), b"hi")
            p = os.path.join(d, "b.jsonl")
            open(p, "w").write('{"q": "hello", "n": 3, "l": ["x", {"y": "z"}]}\nnot json\n')
            self.assertEqual(text_of(p), b"hello\nx\nz\nnot json")  # strings only; bad line kept raw
            p = os.path.join(d, "c.txt.gz")
            open(p, "wb").write(gzip.compress(b"gz"))
            self.assertEqual(text_of(p), b"gz")

    def test_main_counts_shared(self):
        with tempfile.TemporaryDirectory() as d:
            mix = os.path.join(d, "mix")
            os.makedirs(mix)
            open(os.path.join(mix, "mix.txt"), "w").write(words(20))
            open(os.path.join(mix, "skip.md"), "w").write(words(20))  # not a .txt mix file
            held = os.path.join(d, "held.txt")
            open(held, "w").write(words(13))  # shares exactly 1 gram with mix.txt
            out = io.StringIO()
            with redirect_stdout(out):
                bad = main(["mix_check.py", mix, held, os.path.join(d, "missing.txt")])
            self.assertEqual(bad, 1)
            self.assertIn("mix.txt: 1 shared", out.getvalue())
            self.assertIn("8 13-grams checked against 1 held-out files", out.getvalue())  # missing file ignored
            self.assertTrue(out.getvalue().endswith("total shared: 1\n"))


if __name__ == "__main__":
    unittest.main()
